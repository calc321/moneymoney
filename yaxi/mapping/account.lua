-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- YAXI Account Mapper — YAXI account → `MM.Account`

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local M = {}

---@type table<YAXI.RoutexClient.AccountType, MM.AccountTypeConst>
local typeMap = {
  Current = AccountTypeGiro,
  Card = AccountTypeCreditCard,
  Savings = AccountTypeSavings,
  CallMoney = AccountTypeSavings,
  TimeDeposit = AccountTypeFixedTermDeposit,
  Loan = AccountTypeLoan,
  Securities = AccountTypePortfolio,
  Insurance = AccountTypeInsuranceContracts,
  Commerce = AccountTypeOther,
  Rewards = AccountTypeOther,
}

---Derive supported payment types for a YAXI account from its capabilities.
---Returns the connection defaults when capabilities are absent or when
---`SinglePayment` is present; returns `nil` otherwise.
---@param yaxiAccount YAXI.RoutexClient.Result.Account?
---@param connection YAXI.MoneyMoney.Connection
---@return MM.PaymentTypeConst[]?
function M.derivePaymentTypes(yaxiAccount, connection)
  if not yaxiAccount then
    return nil
  end
  if not yaxiAccount.capabilities then
    return connection.paymentTypes
  end
  for _, cap in ipairs(yaxiAccount.capabilities) do
    if cap == "SinglePayment" then
      return connection.paymentTypes
    end
  end
  return nil
end

---Map a YAXI account to an `MM.Account`.
---@param yaxiAccount YAXI.RoutexClient.Result.Account
---@param connection YAXI.MoneyMoney.Connection
---@return MM.Account
function M.mapAccount(yaxiAccount, connection)
  ---@type MM.Account
  local account = {
    iban = yaxiAccount.iban,
    accountNumber = yaxiAccount.number,
    bic = yaxiAccount.bic or connection.bic,
    bankCode = yaxiAccount.bankCode,
    currency = yaxiAccount.currency,
    name = yaxiAccount.displayName or yaxiAccount.name or yaxiAccount.productName,
    owner = yaxiAccount.ownerName,
  }

  if yaxiAccount.type then
    account.type = typeMap[yaxiAccount.type]
    if not account.type then
      log:warn("Unknown YAXI account type: %s", yaxiAccount.type)
    end
  end

  if account.type == AccountTypePortfolio then
    account.portfolio = true
  end

  return account
end

---The provider identifier is independent of MoneyMoney's display account number.
---@param account YAXI.RoutexClient.AccountReference|YAXI.RoutexClient.Result.Account
---@return YAXI.RoutexClient.AccountReference?
function M.reference(account)
  if account.iban and account.iban:find("%S") then
    return { iban = account.iban:gsub("%s+", ""):upper(), currency = account.currency }
  elseif account.number and account.number:find("%S") and account.currency then
    return { number = account.number, currency = account.currency }
  end
end

---@param reference YAXI.RoutexClient.AccountReference
---@return string
function M.referenceKey(reference)
  local currency = reference.currency or ""
  if reference.iban then
    return "iban:" .. currency .. ":" .. reference.iban
  end
  return "number:" .. currency .. ":" .. assert(reference.number)
end

---@param row YAXI.RoutexClient.Result.Account
---@param account MM.Account
local function matchesAccount(row, account)
  local reference = M.reference(row)
  if not reference or (account.currency and row.currency and account.currency ~= row.currency) then
    return false
  end
  if account.iban and account.iban ~= "" then
    return reference.iban == account.iban:gsub("%s+", ""):upper()
  end
  local number = account.accountNumber
  return number ~= nil and (row.number == number or reference.iban == number:gsub("%s+", ""):upper())
end

---A missing currency may match a single row. A MoneyMoney sub-account label
---is never a bank reference.
---@param rows YAXI.RoutexClient.Result.Account[]
---@param account MM.Account
---@return YAXI.RoutexClient.Result.Account?, boolean? ambiguous
function M.findAccount(rows, account)
  ---@type YAXI.RoutexClient.Result.Account?
  local found
  for _, row in ipairs(rows) do
    if matchesAccount(row, account) then
      if found then
        return nil, true
      end
      found = row
    end
  end
  return found
end

---MoneyMoney may pair by display number before considering currency.
---@param rows YAXI.RoutexClient.Result.Account[]
---@param candidate YAXI.RoutexClient.Result.Account
function M.sharesIdentifier(rows, candidate)
  local byIban = { iban = candidate.iban }
  local byNumber = { accountNumber = candidate.number or candidate.iban }
  for _, row in ipairs(rows) do
    if (candidate.iban and matchesAccount(row, byIban)) or matchesAccount(row, byNumber) then
      return true
    end
  end
  return false
end

---@param rows YAXI.RoutexClient.Result.Account[]
---@param installed MM.Account[]
---@param connection YAXI.MoneyMoney.Connection
---@return MM.Account[], YAXI.RoutexClient.Result.Account[], table<string, integer>
function M.discover(rows, installed, connection)
  local accounts, saved = {}, {}
  local existing, excluded, used, counts, referenceCounts = {}, {}, {}, {}, {}
  for _, account in ipairs(installed) do
    local number = account.accountNumber or account.iban
    if number then
      used[number] = used[number] or {}
      local suffix = account.subAccount or ""
      used[number][suffix] = (used[number][suffix] or 0) + 1
    end
    local row, ambiguous = M.findAccount(rows, account)
    if row then
      excluded[row] = excluded[row] or existing[row] ~= nil
      existing[row] = account
    elseif ambiguous then
      for _, candidate in ipairs(rows) do
        if matchesAccount(candidate, account) then
          excluded[candidate] = true
        end
      end
    end
  end

  local candidates = {}
  for _, row in ipairs(rows) do
    local reference = M.reference(row)
    if reference then
      local key = M.referenceKey(reference)
      referenceCounts[key] = (referenceCounts[key] or 0) + 1
      local ok, mapped = pcall(connection.mapAccount, connection, row)
      local account = existing[row] or (ok and mapped or nil)
      local number = account and (account.accountNumber or account.iban)
      if account and number and not excluded[row] then
        counts[number] = (counts[number] or 0) + 1
        candidates[#candidates + 1] = { row = row, account = account, number = number, key = key }
      elseif not ok then
        log:warn("Failed to map a discovered account")
      end
    end
  end

  local newSlots = {}
  for _, item in ipairs(candidates) do
    if referenceCounts[item.key] == 1 and not existing[item.row] then
      local account, number = item.account, item.number
      local suffix = account.subAccount or ""
      if suffix == "" and (counts[number] > 1 or (used[number] and used[number][""])) then
        suffix = account.currency
        account.subAccount = suffix
      end
      if suffix then
        local slots = newSlots[number] or {}
        slots[suffix] = (slots[suffix] or 0) + 1
        newSlots[number] = slots
      end
    end
  end
  for _, item in ipairs(candidates) do
    local number, suffix = item.number, item.account.subAccount or ""
    local reserved = used[number] and used[number][suffix]
    if
      referenceCounts[item.key] == 1
      and (
        (existing[item.row] and reserved == 1) or (newSlots[number] and newSlots[number][suffix] == 1 and not reserved)
      )
    then
      accounts[#accounts + 1], saved[#saved + 1] = item.account, item.row
    end
  end
  return accounts, saved, referenceCounts
end

---Retain prior associations without adding unverified references to balance batches.
---A failed discovery only withholds prior references implicated by this result.
---@param accepted YAXI.RoutexClient.Result.Account[]
---@param prior YAXI.RoutexClient.Result.Account[]
---@param previouslyUnavailable table<string, boolean>
---@param observed table<string, integer?>
---@param legacy YAXI.RoutexClient.Result.Account[]? Released N26 references eligible for individual refresh
---@return table<string, boolean>
function M.retainAccounts(accepted, prior, previouslyUnavailable, observed, legacy)
  local current, unavailable = {}, {}
  local succeeded = #accepted > 0
  for _, row in ipairs(accepted) do
    current[M.referenceKey(assert(M.reference(row)))] = true
  end
  for _, row in ipairs(prior) do
    local key = M.referenceKey(assert(M.reference(row)))
    if not current[key] then
      accepted[#accepted + 1] = row
      if succeeded or observed[key] or previouslyUnavailable[key] then
        unavailable[key] = true
      end
    end
  end
  -- A legacy reference may be requested directly only while discovery has no conflicting evidence.
  for _, row in ipairs(legacy or {}) do
    local reference = M.reference(row)
    if reference and reference.iban and reference.currency then
      local key = M.referenceKey(reference)
      if not current[key] and (observed[key] or previouslyUnavailable[key]) then
        unavailable[key] = true
      end
    end
  end
  return unavailable
end

return M
