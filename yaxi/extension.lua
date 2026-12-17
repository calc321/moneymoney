-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local manifest = require("yaxi.manifest")

local base64 = require("routex-client.util.base64")

local Connection = require("yaxi.connections")
local Session = require("yaxi.session")
local accountMapping = require("yaxi.mapping.account")
local enum = require("yaxi.enum")
local storage = require("yaxi.storage")
local util = require("yaxi.util")

local Phase = enum.Phase
local VopMode = enum.VopMode
---Maximum number of days that `RefreshAccount` may look back beyond the last
---successful refresh. If `since` is older than `lastRefresh - LAST_REFRESH_MAX_AGE_DAYS`,
---it is clamped to `today - LAST_REFRESH_MAX_AGE_DAYS`.
local LAST_REFRESH_MAX_AGE_DAYS = 89

---Warning shown before submitting a transfer to a bank without native Verification of Payee support.
local VOP_WARNING = "This bank does not support Verification of Payee (VoP). "
  .. "Please verify the recipient's name and IBAN yourself before authorizing the transfer.\n\n"
  .. "This warning can be disabled via the suppressVopWarning configuration option."
local demoConnection = require("yaxi.connections.demo")
local errors = require("yaxi.errors")
local interrupt = require("yaxi.interrupt")
local n26 = require("yaxi.connections.n26")
local result = require("yaxi.result")
local service = require("yaxi.service")
local ticketMod = require("yaxi.ticket")
local wise = require("yaxi.connections.wise")

--region State

---@class YAXI.MoneyMoney.Extension : MM.WebBankingExtension
local YAXI = {}

---@type string
local YAXI_API_KEY_ID
---@type string
local YAXI_API_KEY_SECRET

---@type boolean
local YAXI_SUPPRESS_VOP_WARNING = false

---@type YAXI.MoneyMoney.Session?
local session = nil

--endregion State

--region Setup

---Check whether the YAXI API key is configured.
---@return boolean
local function hasApiKey()
  return YAXI_API_KEY_ID ~= nil and YAXI_API_KEY_ID ~= "" and YAXI_API_KEY_SECRET ~= nil and YAXI_API_KEY_SECRET ~= ""
end

---Check whether the configured API key is an integration/test key.
---@return boolean
local function isIntegrationKey()
  if not YAXI_API_KEY_ID then
    return false
  end
  return YAXI_API_KEY_ID:match("^api%-key%-integration") ~= nil or YAXI_API_KEY_ID:match("^test") ~= nil
end

---Register the extension with MoneyMoney.
---Services are filtered based on the configured API key:
---no key → no services; integration/test key → includes demo; production key → excludes demo.
local function register()
  local serviceNames = {}
  ---@type table<MM.PaymentTypeConst, true>
  local paymentTypeSet = {}
  if not hasApiKey() then
    error("No YAXI API key configured. No bank services will be available.")
  else
    local isDemoKey = isIntegrationKey()
    for name, conn in pairs(Connection.registry) do
      if name ~= demoConnection.service or isDemoKey then
        serviceNames[#serviceNames + 1] = name
        for _, pt in ipairs(conn.paymentTypes) do
          paymentTypeSet[pt] = true
        end
      end
    end
  end

  local paymentTypes = {}
  for pt in pairs(paymentTypeSet) do
    paymentTypes[#paymentTypes + 1] = pt
  end

  WebBanking({
    version = manifest.version,
    description = manifest.description,
    services = serviceNames,
    url = manifest.url,
    paymentTypes = paymentTypes,
  })
end

---Initialize the extension with API key credentials and register with MoneyMoney.
---@param config { apiKeyId: string, apiKeySecret: string, suppressVopWarning: boolean? }
function YAXI.setup(config)
  local id = config.apiKeyId
  local secret = config.apiKeySecret
  if id and id ~= "" and not id:match("^api%-key%-") then
    log:warn("API key ID has unexpected format: %s", id)
  end
  if secret and secret ~= "" then
    local decoded = base64.decode(secret)
    if not decoded or #decoded == 0 then
      log:warn("API key secret does not appear to be valid Base64")
    end
  end
  YAXI_API_KEY_ID = id
  YAXI_API_KEY_SECRET = secret
  YAXI_SUPPRESS_VOP_WARNING = config.suppressVopWarning or false

  register()
end

--endregion Setup

--region Helpers

local REDACTED_KEYS = {
  credentials = true,
  tan = true,
}

---Build a debug log line like `"FnName(a=1, b={...})"` from named arguments.
---@param name string
---@param ... any Alternating key, value pairs
local function logCall(name, ...)
  if log.level ~= "DEBUG" then
    return
  end
  local args = { ... }
  local parts = {}
  for i = 1, #args, 2 do
    local key = args[i]
    local value = REDACTED_KEYS[key] and "***" or util.fmt(args[i + 1])
    parts[#parts + 1] = string.format("%s=%s", key, value)
  end
  log:debug("%s(%s)", name, table.concat(parts, ", "))
end

---Shorthand for `errors.protected` bound to the module-level `session`.
---@param fn function
---@param ... any
---@return any
local function protected(fn, ...)
  return errors.protected(session, fn, ...)
end

---@param sess YAXI.MoneyMoney.Session
---@param account MM.Account
---@return YAXI.RoutexClient.AccountReference?, YAXI.RoutexClient.Result.Account?, string? errorMessage
local function resolveAccount(sess, account)
  local rows, unavailable = storage.getAccountRows(sess.connection.id)
  local isWise = sess.connection.id == wise.id
  if rows then
    local suffix = account.subAccount
    if isWise and account.currency and suffix and account.currency ~= suffix and suffix:match("^[A-Z][A-Z][A-Z]$") then
      local sibling = { iban = account.iban, accountNumber = account.accountNumber, currency = suffix }
      local match, ambiguous = accountMapping.findAccount(rows, sibling)
      if match or ambiguous then
        return nil
      end
    end
    local row, ambiguous = accountMapping.findAccount(rows, account)
    local reference = row and accountMapping.reference(row)
    if reference then
      if unavailable and unavailable[accountMapping.referenceKey(reference)] then
        return nil
      end
      reference.currency = reference.currency or account.currency
    end
    if row or ambiguous or sess.connection.id ~= n26.id then
      return reference, row
    end
  elseif isWise then
    return nil, nil, "Please choose 'Look for New Accounts' for your YAXI Wise connection, then refresh again."
  end

  -- Released versions stored account metadata by IBAN and a separate reference list.
  local candidates = storage.getAccounts() or {}
  local saved, ambiguous = accountMapping.findAccount(candidates, account)
  if ambiguous then
    return nil
  end
  if rows then
    -- A partial N26 discovery may omit an existing account from released storage.
    local legacyReference = saved and accountMapping.reference(saved)
    if
      not legacyReference
      or not legacyReference.iban
      or not account.iban
      or not account.currency
      or legacyReference.currency ~= account.currency
      or (unavailable and unavailable[accountMapping.referenceKey(legacyReference)])
    then
      return nil
    end
  end
  local iban = account.iban or (saved and saved.iban)
  if not iban then
    return nil
  end
  local currency = account.currency or (saved and saved.currency)
  local row = storage.getAccountsData()[iban] --[[@as YAXI.RoutexClient.Result.Account?]]
  if row and row.currency and currency and row.currency ~= currency then
    row = nil
  end
  return accountMapping.reference({ iban = iban, currency = currency or (row and row.currency) }), row
end

---Clamp `since` to prevent overly broad date ranges on recurring refreshes.
---@param sess YAXI.MoneyMoney.Session
---@param reference YAXI.RoutexClient.AccountReference
---@param since MM.Timestamp?
---@return MM.Timestamp?
local function clampSince(sess, reference, since)
  if sess.sessionType ~= "refresh" or not since then
    return since
  end
  local history = storage.getLastRefresh()
  local connectionId = sess.connection.id
  local key = connectionId .. ":" .. accountMapping.referenceKey(reference)
  local lastRefresh = history[key]
  if not lastRefresh and connectionId ~= wise.id and reference.iban and history[reference.iban] then
    local selector = { iban = reference.iban } --[[@as MM.Account]]
    local legacy, ambiguous = accountMapping.findAccount(storage.getAccounts() or {}, selector)
    local _, shared = accountMapping.findAccount(storage.getAccountRows(connectionId) or {}, selector)
    if legacy and not ambiguous and not shared and legacy.currency == reference.currency then
      lastRefresh = history[reference.iban]
    end
  end
  if not lastRefresh then
    return since
  end
  local maxAgeSince = lastRefresh - LAST_REFRESH_MAX_AGE_DAYS * 86400
  if since >= maxAgeSince then
    return since
  end
  local clamped = os.time() - LAST_REFRESH_MAX_AGE_DAYS * 86400
  log:info(
    "Account %s: clamping since from %s to %s (last refresh %s, max age %d days)",
    key,
    os.date("%Y-%m-%d", since),
    os.date("%Y-%m-%d", clamped),
    os.date("%Y-%m-%d", lastRefresh),
    LAST_REFRESH_MAX_AGE_DAYS
  )
  MM.printStatus(string.format("Limiting transaction history to %d days.", LAST_REFRESH_MAX_AGE_DAYS))
  return clamped
end

---Fetch balances for all accounts if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param reference YAXI.RoutexClient.AccountReference
---@param key string
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchBalances(sess, reference, key, accountName)
  if sess.balancesCache and sess.balancesCache[key] ~= nil then
    return nil
  end
  MM.printStatus(string.format("Fetching balances for %s…", accountName or reference.iban or reference.number))
  local references, remaining = { reference }, {}
  local rows, unavailable = storage.getAccountRows(sess.connection.id)
  if not rows and sess.connection.id ~= wise.id then
    local legacy = storage.getAccounts() or {}
    if accountMapping.findAccount(legacy, { iban = reference.iban, currency = reference.currency }) then
      rows = legacy
    end
  end
  for _, row in ipairs(rows or {}) do
    local candidate = accountMapping.reference(row)
    if candidate and not (candidate.iban == reference.iban and not candidate.currency) then
      local candidateKey = accountMapping.referenceKey(candidate)
      if
        candidateKey ~= key
        and not (unavailable and unavailable[candidateKey])
        and not (sess.balancesCache and sess.balancesCache[candidateKey] ~= nil)
      then
        remaining[candidateKey] = remaining[candidateKey] == nil and candidate or false
      end
    end
  end
  for _, candidate in pairs(remaining) do
    if candidate then
      references[#references + 1] = candidate
    end
  end
  sess.balanceReferences = references
  local challenge = interrupt.mapToChallenge(sess, service.callBalances(sess, references))
  if challenge then
    sess.phase = Phase.Balances
    return challenge
  end
  result.cacheBalances(sess, references, sess:resultData())
  return nil
end

---Fetch transactions for a single account if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param reference YAXI.RoutexClient.AccountReference
---@param key string
---@param since integer
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchTransactions(sess, reference, key, since, accountName)
  if
    not sess.balancesCache
    or not sess.balancesCache[key]
    or (sess.transactionsCache and sess.transactionsCache[key])
  then
    return nil
  end
  MM.printStatus(string.format("Fetching transactions for %s…", accountName or reference.iban or reference.number))
  local challenge = interrupt.mapToChallenge(sess, service.callTransactions(sess, reference, since))
  if challenge then
    sess.phase = Phase.Transactions
    return challenge
  end
  result.cacheTransactions(sess, key, sess:resultData())
  return nil
end

---Build the final refresh response and record the last-refresh timestamp.
---@param sess YAXI.MoneyMoney.Session
---@param key string
---@param paymentTypes MM.PaymentTypeConst[]? Per-account payment types reported in the response
---@return MM.RefreshAccountResponse
local function finishRefresh(sess, key, paymentTypes)
  local response = result.buildRefreshResponse(sess, key, paymentTypes)
  local history = storage.getLastRefresh()
  history[sess.connection.id .. ":" .. key] = os.time()
  storage.setLastRefresh(history)
  return response
end

--endregion Helpers

--region Callbacks

function YAXI.SupportsBank(protocol, bankCode, _fetchStatements, _fetchScheduledPayments, isPaymentSession)
  logCall("SupportsBank", "protocol", protocol, "bankCode", bankCode, "isPaymentSession", isPaymentSession)

  if protocol ~= ProtocolWebBanking then
    return false
  end
  local conn = Connection.registry[bankCode]
  if not conn or (isPaymentSession and #conn.paymentTypes == 0) then
    return false
  end
  ---@type MM.SupportsBankResponse
  return {
    url = conn.url,
    since = conn.since,
  }
end

function YAXI.InitializeSession2(protocol, bankCode, step, credentials, interactive, tanMethods, sessionType)
  logCall(
    "InitializeSession2",
    "protocol",
    protocol,
    "bankCode",
    bankCode,
    "step",
    step,
    "credentials",
    credentials,
    "interactive",
    interactive,
    "tanMethods",
    tanMethods,
    "sessionType",
    sessionType
  )
  if step == 1 and not hasApiKey() then
    return "YAXI API key not configured. Get your free key at https://hub.yaxi.tech"
  end

  return protected(function()
    if sessionType == "new account" and step == 1 then
      local conn = Connection.registry[bankCode] or error("Unsupported bank: " .. bankCode)
      local sess = Session:new(conn, YAXI_API_KEY_ID, YAXI_API_KEY_SECRET, manifest.version)
      session = sess
      sess.sessionType = sessionType
      sess.interactive = interactive
      sess:setCredentials(credentials --[[@as MM.LoginCredentials]])
      MM.printStatus("Fetching accounts…")
      local obResponse = service.callAccounts(sess)
      return interrupt.mapToChallenge(sess, obResponse)
    elseif sessionType == "new account" then
      assert(session, "No active session")
      local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
      return interrupt.mapToChallenge(session, obResponse)
    elseif step == 1 then
      -- `"refresh"` or `"payment"`: create session, defer service calls
      local conn = Connection.registry[bankCode] or error("Unsupported bank: " .. bankCode)
      if sessionType == "payment" and #conn.paymentTypes == 0 then
        session = nil
        return "Payments are disabled for this bank connection."
      end
      local sess = Session:new(conn, YAXI_API_KEY_ID, YAXI_API_KEY_SECRET, manifest.version)
      session = sess
      sess.sessionType = sessionType
      sess.interactive = interactive
      sess:setCredentials(credentials --[[@as MM.LoginCredentials]])
      return nil
    end
    -- step 2+ shouldn't happen for refresh/payment init
    return nil
  end)
end

function YAXI.ListAccounts(_knownAccounts)
  logCall("ListAccounts")
  return protected(function()
    if not session or not session.result then
      return "The session initialization did not produce a valid list of accounts"
    end

    local rows = session:resultData()
    if not rows then
      return "The session initialization did not produce a valid list of accounts"
    end
    local installed = session.existingAccounts or {}
    local connectionId = session.connection.id
    local restricted = {}
    if connectionId == wise.id then
      local eligible = {}
      for _, row in ipairs(rows) do
        if row.currency and row.currency:match("^[A-Z][A-Z][A-Z]$") then
          local reference = accountMapping.reference(row)
          if reference then
            if row.status == "Terminated" or row.status == "Blocked" then
              restricted[accountMapping.referenceKey(reference)] = 1
            else
              eligible[#eligible + 1] = row
            end
          end
        end
      end
      rows = {}
      for _, row in ipairs(eligible) do
        local key = accountMapping.referenceKey(assert(accountMapping.reference(row)))
        if not restricted[key] then
          rows[#rows + 1] = row
        end
      end
    end
    local accounts, saved, observed = accountMapping.discover(rows, installed, session.connection)
    local prior, unavailable = storage.getAccountRows(connectionId)
    local rediscoveryRejected = false
    if connectionId == wise.id and #installed == 0 and prior then
      for _, row in ipairs(saved) do
        if accountMapping.sharesIdentifier(prior, row) then
          rediscoveryRejected = true
          break
        end
      end
    end
    if rediscoveryRejected then
      -- Keep the installed snapshot while applying status evidence to known references.
      unavailable = unavailable or {}
      for _, row in ipairs(saved) do
        if row.status == "Available" then
          unavailable[accountMapping.referenceKey(assert(accountMapping.reference(row)))] = nil
        end
      end
      accounts, saved, observed = {}, {}, {}
    end
    for key, count in pairs(restricted) do
      observed[key] = count
    end
    if rediscoveryRejected or #accounts > 0 or (prior and next(observed)) then
      local legacy = connectionId == n26.id and storage.getAccounts() or nil
      local withheld = accountMapping.retainAccounts(saved, prior or {}, unavailable or {}, observed, legacy)
      storage.setAccountRows(connectionId, saved, withheld)
    end
    if rediscoveryRejected then
      return "MoneyMoney did not supply the existing accounts for rediscovery."
    end
    if #accounts == 0 then
      return "YAXI did not supply any unambiguous accounts."
    end
    return accounts
  end)
end

---@return MM.RefreshAccountResponse|MM.SessionChallenge|MM.ErrorMessage
function YAXI.RefreshAccount(account, since, isKnownTransactionId, step, credentials)
  logCall(
    "RefreshAccount",
    "account",
    account,
    "since",
    since,
    "isKnownTransactionId",
    isKnownTransactionId,
    "step",
    step,
    "credentials",
    credentials
  )
  return protected(function()
    assert(session, "No active session")
    local reference, row, resolveError = resolveAccount(session, account)
    if not reference then
      return resolveError or "YAXI could not resolve an unambiguous reference for this account."
    end
    local key = accountMapping.referenceKey(reference)
    since = clampSince(session, reference, since)
    local paymentTypes = #session.connection.paymentTypes == 0 and {}
      or accountMapping.derivePaymentTypes(row, session.connection)

    if step == 1 or not step then
      session.refreshKey = key
      local challenge = fetchBalances(session, reference, key, account.name)
        or fetchTransactions(session, reference, key, since or 0, account.name)
      return challenge or finishRefresh(session, key, paymentTypes)
    end

    assert(session.refreshKey == key, "The refresh challenge belongs to another account.")
    -- step > 1: respond to interrupt
    local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
    local challenge = interrupt.mapToChallenge(session, obResponse)
    if challenge then
      return challenge
    end

    -- Cache the completed phase's result
    if session.phase == Phase.Balances then
      result.cacheBalances(session, assert(session.balanceReferences), session:resultData())
    elseif session.phase == Phase.Transactions then
      result.cacheTransactions(session, key, session:resultData())
    end

    -- Continue with remaining phases
    challenge = fetchBalances(session, reference, key, account.name)
      or fetchTransactions(session, reference, key, since or 0, account.name)
    return challenge or finishRefresh(session, key, paymentTypes)
  end)
end

function YAXI.FetchScheduledPayments(account)
  logCall("FetchScheduledPayments", "account", account)
  return protected(function()
    assert(session, "No active session")
    -- Returning `nil` keeps the scheduled payments MoneyMoney already knows
    if not session.connection.standingOrders or not session.credentials.connectionData then
      return nil
    end

    local iban = assert(account.iban, "Account has no IBAN")
    local obResponse = service.callStandingOrders(session, iban, account.currency)
    if not obResponse then
      return nil
    end
    session:storeResponse(obResponse)
    return result.buildScheduledPaymentsResponse(session:resultData())
  end)
end

function YAXI.GetTanMethods(account)
  logCall("GetTanMethods", "account", account)
  return protected(function()
    for _, conn in pairs(Connection.registry) do
      local bankInfo = BankInfo(account.bankCode or "")
      if conn.bic and (conn.bic == account.bic or bankInfo and bankInfo.bic == conn.bic) then
        return conn:getEffectiveTanMethods()
      end
    end

    error(string.format("No connection found for BIC %s", account.bic))
  end)
end

function YAXI.SubmitPayment(step, account, payment, tanMethod, credentials)
  logCall(
    "SubmitPayment",
    "step",
    step,
    "account",
    account,
    "payment",
    payment,
    "tanMethod",
    tanMethod,
    "credentials",
    credentials
  )
  return protected(function()
    assert(session, "No active session")
    if #session.connection.paymentTypes == 0 then
      return "Payments are disabled for this bank connection."
    end

    if step == 1 then
      session:resetInterruptState()

      -- Banks without native VoP get a synthetic confirmation BEFORE `callTransfer`,
      -- so the user can still verify (and abort) while no transfer is in flight.
      -- The `vop` field gates: MoneyMoney shows its payee verification sheet
      -- and continues only once the user confirms; `poll` plays no role here.
      if session.connection.vop == VopMode.None and not YAXI_SUPPRESS_VOP_WARNING then
        session.pendingVopWarning = true
        return {
          status = "pending",
          challenge = VOP_WARNING,
          poll = true,
          vop = VOP_WARNING,
        }
      end
    end

    if session.pendingVopWarning then
      session.pendingVopWarning = nil
      MM.printStatus("Submitting transfer…")
      local obResponse = service.callTransfer(session, account, payment, payment.type or PaymentTypeTransfer)
      return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
    end

    if step == 1 then
      MM.printStatus("Submitting transfer…")
      local obResponse = service.callTransfer(session, account, payment, payment.type or PaymentTypeTransfer)
      return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
    end

    if session.result then
      local ticketId = session.activeTicket and ticketMod.getId(session.activeTicket) or nil
      return { status = "accepted", orderId = ticketId }
    end
    local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
    return interrupt.mapToPaymentResponse(session, obResponse, tanMethod)
  end)
end

function YAXI.MapAccount(account)
  logCall("MapAccount", "account", account)
  return protected(function()
    if not session then
      return nil
    end

    if session.sessionType == "new account" then
      session.existingAccounts = session.existingAccounts or {}
      session.existingAccounts[#session.existingAccounts + 1] = account
      return nil
    end

    local _, row = resolveAccount(session, account)
    if row then
      local mapped = session.connection:mapAccount(row)
      mapped.name = mapped.name or account.name
      mapped.owner = mapped.owner or account.owner
      mapped.type = mapped.type or account.type
      mapped.portfolio = mapped.portfolio or account.portfolio
      mapped.accountNumber, mapped.subAccount = account.accountNumber, account.subAccount
      mapped.bankCode, mapped.currency, mapped.iban, mapped.bic =
        account.bankCode, account.currency, account.iban, account.bic
      return mapped
    end

    return nil
  end)
end

function YAXI.EndSession()
  logCall("EndSession")
  if session then
    session:persist()
  end

  local name = session and session.connection.service or "unknown"
  local stats = service.getUsageStats()
  log:info(
    "%s usage this month so far: %d total (accounts=%d, balances=%d, transactions=%d, standingOrders=%d, transfer=%d)",
    name,
    stats.total,
    stats.accounts,
    stats.balances,
    stats.transactions,
    stats.standingOrders,
    stats.transfer
  )
end

--endregion Callbacks

--region Exports

SupportsBank = YAXI.SupportsBank
InitializeSession2 = YAXI.InitializeSession2
ListAccounts = YAXI.ListAccounts
RefreshAccount = YAXI.RefreshAccount
FetchScheduledPayments = YAXI.FetchScheduledPayments
GetTanMethods = YAXI.GetTanMethods
MapAccount = YAXI.MapAccount
SubmitPayment = YAXI.SubmitPayment
EndSession = YAXI.EndSession

return YAXI

--endregion Exports
