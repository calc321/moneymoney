-- SPDX-License-Identifier: MIT
-- Author: Vincent Haupert <vincent.haupert@yaxi.tech>

-- Typed access to MoneyMoney's `LocalStorage`. Tables read back carry no metatables.

local StorageKey = require("yaxi.enum").StorageKey

local M = {}

---Released IBAN and currency pairs, a subset of the account row fields.
---@return YAXI.RoutexClient.Result.Account[]?
function M.getAccounts()
  return LocalStorage[StorageKey.Accounts]
end

---YAXI account data by IBAN.
---@return table<string, YAXI.RoutexClient.Result.Account>
function M.getAccountsData()
  return LocalStorage[StorageKey.AccountsData] or {}
end

---Provider rows and withheld references for one YAXI connection.
---@param connectionId string
---@return YAXI.RoutexClient.Result.Account[]?, table<string, boolean>?
function M.getAccountRows(connectionId)
  local data = LocalStorage[StorageKey.AccountsData .. ":" .. connectionId]
  if data then
    return data.providerAccounts, data.unavailable
  end
end

---@param connectionId string
---@param rows YAXI.RoutexClient.Result.Account[]
---@param unavailable table<string, boolean>
function M.setAccountRows(connectionId, rows, unavailable)
  local data = LocalStorage --[[@as table<string, any>]]
  data[StorageKey.AccountsData .. ":" .. connectionId] = { providerAccounts = rows, unavailable = unavailable }
end

---Discovered TAN method `hbciMethod` codes by connection ID.
---@return table<string, string[]>
function M.getTanMethods()
  return LocalStorage[StorageKey.TanMethods] or {}
end

---@param byConnectionId table<string, string[]>
function M.setTanMethods(byConnectionId)
  LocalStorage[StorageKey.TanMethods] = byConnectionId
end

---Service call counts by month (`"YYYY-MM"`) and service.
---@return table<string, table<string, integer>>
function M.getUsage()
  return LocalStorage[StorageKey.Usage] or {}
end

---@param usage table<string, table<string, integer>>
function M.setUsage(usage)
  LocalStorage[StorageKey.Usage] = usage
end

---Last refresh timestamps by connection and account reference. Releases used bare IBANs.
---@return table<string, integer>
function M.getLastRefresh()
  return LocalStorage[StorageKey.LastRefresh] or {}
end

---@param timestamps table<string, integer>
function M.setLastRefresh(timestamps)
  LocalStorage[StorageKey.LastRefresh] = timestamps
end

---@param connectionId string
---@return binary?
function M.getConnectionData(connectionId)
  return LocalStorage[connectionId]
end

---@param connectionId string
---@param connectionData binary?
function M.setConnectionData(connectionId, connectionData)
  LocalStorage[connectionId] = connectionData
end

---@param connectionId string
function M.clearSession(connectionId)
  LocalStorage[connectionId .. ":session"] = nil
end

return M
