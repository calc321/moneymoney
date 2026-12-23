-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Result decoding and caching for YAXI service responses.

local log = (require("routex-client.logging") --[[@as lualogging]]).defaultLogger()

local accountMapping = require("yaxi.mapping.account")
local balanceMapping = require("yaxi.mapping.balance")
local base64 = require("routex-client.util.base64")
local jwt = require("routex-client.jwt")
local standingOrderMapping = require("yaxi.mapping.standing_order")

local M = {}

---Decode and verify a YAXI `Result` JWT (HMAC-SHA256), returning the `data` payload.
---
---The JWT payload structure is: `{ data: { id, service, data: <T> } }`.
---The outer `data` is the YAXI ticket claim; the inner `data` contains the
---service-specific result (e.g., accounts array, balances, transactions).
---@param resultJWT string
---@param apiKeySecret string Base64-encoded API key secret
---@return any The service-specific result data
function M.decodeResultData(resultJWT, apiKeySecret)
  local apiKeyBinary = base64.decode(apiKeySecret) or error("Failed to decode API key secret")
  local payload = jwt.decode(resultJWT, apiKeyBinary, "HS256")
  return payload.data.data
end

---Cache only balances attributable to the requested reference.
---@param sess YAXI.MoneyMoney.Session
---@param ref YAXI.RoutexClient.AccountReference
---@param balancesData YAXI.RoutexClient.Result.Balances?
function M.cacheBalances(sess, ref, balancesData)
  local key = accountMapping.referenceKey(ref)
  sess.balancesCache = sess.balancesCache or {}
  sess.balancesCache[key] = false
  ---@type YAXI.RoutexClient.Result.Balances.Payload.Entry[]?
  local entries
  for _, payload in ipairs(balancesData and balancesData.balances or {}) do
    local account = payload.account
    local returned = account
      and accountMapping.reference(account.iban, account.number, account.currency or ref.currency)
    if returned and accountMapping.referenceKey(returned) == key then
      if entries then
        return -- More than one payload claims the requested account.
      end
      entries = {}
      for _, entry in ipairs(payload.balances or {}) do
        if entry.currency == ref.currency then
          entries[#entries + 1] = entry
        end
      end
    end
  end
  if entries and #entries > 0 then
    sess.balancesCache[key] = balanceMapping.pickBalance(entries)
  end
end

---Store decoded transactions in the session's `transactionsCache` for the given reference key.
---@param sess YAXI.MoneyMoney.Session
---@param key string
---@param yaxiTransactions YAXI.RoutexClient.Result.Transaction[]?
function M.cacheTransactions(sess, key, yaxiTransactions)
  ---@type MM.Transaction[]
  local transactions = {}
  for _, tx in ipairs(yaxiTransactions or {}) do
    local mapped = sess.connection:mapTransaction(tx)
    if mapped then
      table.insert(transactions, mapped)
    end
  end

  sess.transactionsCache = sess.transactionsCache or {}
  sess.transactionsCache[key] = transactions
  log:debug("Cached %d transactions for %s", #transactions, key)
end

---Build the final `RefreshAccount` response from cached balances + transactions.
---@param sess YAXI.MoneyMoney.Session
---@param key string
---@param paymentTypes MM.PaymentTypeConst[]? Per-account payment types reported in the response
---@return MM.RefreshAccountResponse
function M.buildRefreshResponse(sess, key, paymentTypes)
  local balanceResult = sess.balancesCache and sess.balancesCache[key]
  if not balanceResult then
    -- A fabricated zero balance would silently show the account as empty
    error(string.format("The bank did not provide a balance for account %s.", key), 0)
  end

  local transactions = sess.transactionsCache and sess.transactionsCache[key] or {}

  log:debug(
    "Refresh result for %s: balance=%.2f, pendingBalance=%s, transactions=%d",
    key,
    balanceResult.balance,
    balanceResult.pendingBalance and string.format("%.2f", balanceResult.pendingBalance) or "nil",
    #transactions
  )

  ---@type MM.RefreshAccountResponse
  return {
    balance = balanceResult.balance,
    pendingBalance = balanceResult.pendingBalance,
    transactions = transactions,
    paymentTypes = paymentTypes,
  }
end

---Build the `FetchScheduledPayments` response from decoded standing orders.
---@param standingOrders YAXI.RoutexClient.Result.StandingOrder[]?
---@return MM.FetchScheduledPaymentsResponse
function M.buildScheduledPaymentsResponse(standingOrders)
  assert(standingOrders, "No standing orders data")

  local payments = standingOrderMapping.mapStandingOrders(standingOrders)
  log:debug("Mapped %d standing orders", #payments)
  return { payments = payments }
end

return M
