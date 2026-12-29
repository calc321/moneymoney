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
local result = require("yaxi.result")
local service = require("yaxi.service")
local ticketMod = require("yaxi.ticket")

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

---@param data YAXI.MoneyMoney.AccountData
---@param ref YAXI.RoutexClient.AccountReference
local function accountData(data, ref)
  local key = accountMapping.referenceKey(ref)
  local row = data[key]
  if row ~= nil then
    return row, key
  end
  local legacy = ref.iban and data[ref.iban]
  return legacy and legacy.currency == ref.currency and legacy or nil, key
end

---Find a unique current IBAN row, retaining duplicate and rejected references.
---@param data YAXI.MoneyMoney.AccountData
---@param iban string
---@return YAXI.RoutexClient.Result.Account|false|nil
local function uniqueIbanRow(data, iban)
  local match
  for key, row in pairs(data) do
    if key:match("^iban:[^:]*:(.+)$") == iban then
      if match or row == false then
        return false
      end
      match = row
    end
  end
  return match
end

---@param number string?
---@return string?
local function strippedNumber(number)
  return number and number:match("^%d+$") and number:gsub("^0+", "") or nil
end

---@param data YAXI.MoneyMoney.AccountData
---@param number string
---@param currency string?
local function resolveReadNumber(data, number, currency)
  local stripped = strippedNumber(number)
  if not stripped then
    return number
  end
  local original, ibanAlias
  for key, row in pairs(data) do
    local kind, keyCurrency, candidate = key:match("^([%a-]+):([^:]*):(.+)$")
    if kind == "iban" then
      keyCurrency = row and row.currency or nil
      candidate = row and row.number or nil
    end
    if keyCurrency == currency and strippedNumber(candidate) == stripped then
      if kind == "number" then
        assert(row ~= false and (not original or original == candidate), "Ambiguous account reference")
        original = candidate
      elseif kind == "iban" or kind == "alias-number" then
        ibanAlias = true
      end
    end
  end
  -- A competing IBAN alias matters when discovery also provides a number reference.
  assert(not (original and ibanAlias), "Ambiguous account reference")
  return original or number
end

---Resolve the provider reference, cache key and metadata from one discovery snapshot.
---@param account MM.Account
local function resolveReadAccount(account)
  local ref = assert(
    accountMapping.reference(account.iban, account.accountNumber, account.currency),
    "Account has no usable reference"
  )
  local data = storage.getAccountsData()
  if ref.number then
    ref.number = resolveReadNumber(data, ref.number, ref.currency)
  end

  local row, key = accountData(data, ref)
  assert(row ~= false, "Ambiguous account reference")
  if not row and ref.iban then
    -- Discovery can omit currency. Its metadata is independent from the host's read currency.
    local unqualified = data[accountMapping.referenceKey({ iban = ref.iban })]
    local legacy = data[ref.iban]
    if unqualified and uniqueIbanRow(data, ref.iban) == unqualified then
      row = unqualified
    elseif legacy and (legacy.currency == nil or legacy.currency == "") and uniqueIbanRow(data, ref.iban) == nil then
      row = legacy
    end
  end
  return ref, key, row
end

---@param account MM.Account
---@return YAXI.RoutexClient.DebtorAccountReferencePlain?, string?
local function paymentReference(account)
  local iban = account.iban
  if not iban or not iban:find("%S") then
    return nil, "Payments require a debtor IBAN."
  end
  return { iban = iban, currency = account.currency ~= "" and account.currency or nil }
end

---Clamp `since` to prevent overly broad date ranges on recurring refreshes.
---@param sess YAXI.MoneyMoney.Session
---@param key string
---@param since MM.Timestamp?
---@param ref YAXI.RoutexClient.AccountReference
---@return MM.Timestamp?
local function clampSince(sess, key, since, ref)
  if sess.sessionType ~= "refresh" or not since then
    return since
  end
  local history = storage.getLastRefresh()
  local lastRefresh = history[key] ---@type integer?
  if not lastRefresh and ref.iban and history[ref.iban] then
    for _, old in ipairs(storage.getAccounts() or {}) do
      if old.iban == ref.iban and old.currency == ref.currency then
        lastRefresh = history[ref.iban]
        break
      end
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

---Fetch balances for one account if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param ref YAXI.RoutexClient.AccountReference
---@param key string
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchBalances(sess, ref, key, accountName)
  -- `false` marks an account the bank did not deliver; do not re-fetch it
  if sess.balancesCache and sess.balancesCache[key] ~= nil then
    return nil
  end
  MM.printStatus(string.format("Fetching balances for %s…", accountName or ref.iban or ref.number))
  local challenge = interrupt.mapToChallenge(sess, service.callBalances(sess, { ref }))
  if challenge then
    sess.phase = Phase.Balances
    return challenge
  end
  result.cacheBalances(sess, ref, sess:resultData())
  return nil
end

---Fetch transactions for a single account if not already cached. Returns a challenge on interrupt.
---@param sess YAXI.MoneyMoney.Session
---@param ref YAXI.RoutexClient.AccountReference
---@param key string
---@param since integer
---@param accountName string?
---@return MM.SessionChallenge?
local function fetchTransactions(sess, ref, key, since, accountName)
  assert(
    sess.balancesCache and sess.balancesCache[key],
    string.format("The bank did not provide a balance for account %s.", ref.iban or ref.number)
  )
  if sess.transactionsCache and sess.transactionsCache[key] then
    return nil
  end
  MM.printStatus(string.format("Fetching transactions for %s…", accountName or ref.iban or ref.number))
  local challenge = interrupt.mapToChallenge(sess, service.callTransactions(sess, ref, since))
  if challenge then
    sess.phase = Phase.Transactions
    return challenge
  end
  result.cacheTransactions(sess, key, sess:resultData())
  return nil
end

---Build the final refresh response and record the last-refresh timestamp.
---@param sess YAXI.MoneyMoney.Session
---@param ref YAXI.RoutexClient.AccountReference
---@param key string
---@param paymentTypes MM.PaymentTypeConst[]?
---@return MM.RefreshAccountResponse
local function finishRefresh(sess, ref, key, paymentTypes)
  local response = result.buildRefreshResponse(sess, key, paymentTypes, ref.iban or ref.number)
  local history = storage.getLastRefresh()
  history[key] = os.time()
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
  if not conn then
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

function YAXI.ListAccounts(knownAccounts)
  logCall("ListAccounts", "knownAccounts", knownAccounts)
  return protected(function()
    if not session or not session.result then
      return "The session initialization did not produce a valid list of accounts"
    end

    local installed = session.discoveredIdentities or {}
    local data, aliases, candidates, counts = {}, {}, {}, {}
    local slots, installedIbans, installedPairs = {}, {}, {}
    for key, account in pairs(installed) do
      local number = account.accountNumber or account.iban or ""
      counts[number] = 1
      if account.iban then
        installedIbans[account.iban] = true
      end
      installedPairs[string.format("%q:%q", number, account.currency)] = true
      local slot = string.format("%q:%q", number, account.subAccount or "")
      slots[slot] = slots[slot] == nil and key or false
    end

    for _, row in ipairs(session:resultData() or {}) do
      local ref = accountMapping.reference(row.iban, row.number, row.currency)
      if ref then
        local key = accountMapping.referenceKey(ref)
        data[key] = data[key] == nil and row or false
        local alias = ref.iban and accountMapping.reference(nil, row.number, row.currency)
        if alias then
          local aliasKey = accountMapping.referenceKey(alias)
          aliases[aliasKey] = aliases[aliasKey] == nil and key or false
        end
        local ok, account = pcall(session.connection.mapAccount, session.connection, row)
        if ok and account then
          local number = account.accountNumber or ref.iban or ""
          if ref.currency then
            counts[number] = (counts[number] or 0) + 1
          end
          candidates[#candidates + 1] = { key = key, ref = ref, account = account, number = number }
        end
      end
    end
    -- Number aliases on IBAN rows also count as claims.
    for key, ibanKey in pairs(aliases) do
      if not ibanKey or data[key] ~= nil then
        data[key] = false
      elseif data[ibanKey] == false then
        -- A duplicate IBAN loses its row, but still claims this number.
        data["alias-" .. key] = false
      end
    end

    local listed = {}
    for _, item in ipairs(candidates) do
      local account = item.account
      local existing = installed[item.key]
      local pair = string.format("%q:%q", item.number, account.currency)
      local usable = data[item.key]
      if item.ref.iban and not item.ref.currency then
        if uniqueIbanRow(data, item.ref.iban) == false then
          data[item.key], usable = false, false
        elseif counts[item.number] and not existing then
          -- An unqualified new row must not take a known MoneyMoney slot.
          usable = false
        end
      end
      if usable and (existing or not installedPairs[pair]) then
        if existing then
          account.subAccount = existing.subAccount
        elseif not account.subAccount and ((counts[item.number] or 0) > 1 or installedIbans[account.iban]) then
          account.subAccount = account.currency
        end
        local slot = string.format("%q:%q", item.number, account.subAccount or "")
        local owner = slots[slot]
        if owner == nil or owner == item.key then
          slots[slot], item.slot = item.key, slot
        elseif owner and not installed[owner] then
          slots[slot] = false
        end
      elseif not existing and installedPairs[pair] and not account.iban then
        data[item.key] = false
      end
    end
    for _, item in ipairs(candidates) do
      if item.slot and slots[item.slot] == item.key then
        listed[#listed + 1] = item.account
      end
    end
    storage.setAccountsData(data)
    return listed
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
    local ref, key, row = resolveReadAccount(account)
    since = clampSince(session, key, since, ref)
    local paymentTypes = {} ---@type MM.PaymentTypeConst[]?
    if ref.iban then
      paymentTypes = accountMapping.derivePaymentTypes(row, session.connection)
    end

    if step and step ~= 1 then
      local obResponse = service.respondToInterrupt(session, credentials --[[@as MM.TanCredentials|MM.TanMethod[] ]])
      local challenge = interrupt.mapToChallenge(session, obResponse)
      if challenge then
        return challenge
      end
      if session.phase == Phase.Balances then
        result.cacheBalances(session, ref, session:resultData())
      elseif session.phase == Phase.Transactions then
        result.cacheTransactions(session, key, session:resultData())
      end
    end

    local challenge = fetchBalances(session, ref, key, account.name)
      or fetchTransactions(session, ref, key, since or 0, account.name)
    return challenge or finishRefresh(session, ref, key, paymentTypes)
  end)
end

function YAXI.FetchScheduledPayments(account)
  logCall("FetchScheduledPayments", "account", account)
  return protected(function()
    assert(session, "No active session")
    local ref = paymentReference(account)

    -- Returning `nil` keeps the scheduled payments MoneyMoney already knows
    if not ref or not session.connection.standingOrders or not session.credentials.connectionData then
      return nil
    end

    local obResponse = service.callStandingOrders(session, ref.iban, ref.currency)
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
      if bankInfo and bankInfo.bic == conn.bic or conn.bic == account.bic then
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

    if session.pendingVopWarning or step == 1 then
      session.pendingVopWarning = nil
      local ref, err = paymentReference(account)
      if not ref then
        return err
      end
      MM.printStatus("Submitting transfer…")
      local obResponse = service.callTransfer(session, ref, payment, payment.type or PaymentTypeTransfer)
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

    local ref = accountMapping.reference(account.iban, account.accountNumber, account.currency)
    if not ref then
      return nil
    end
    if session.sessionType == "new account" then
      session.discoveredIdentities = session.discoveredIdentities or {}
      session.discoveredIdentities[accountMapping.referenceKey(ref)] = account
      return nil
    end
    local row = accountData(storage.getAccountsData(), ref)
    if row then
      local mapped = session.connection:mapAccount(row)
      if mapped.accountNumber == account.accountNumber and mapped.bankCode == account.bankCode then
        mapped.subAccount = account.subAccount
        return mapped
      end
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
