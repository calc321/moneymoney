-- SPDX-License-Identifier: MIT

---@type YAXI.MoneyMoney.Connection.Config
return {
  id = "connection-573e9be6-4c1c-4ac4-b4e6-83a0f1dc8057",
  service = "YAXI Wise",
  url = "https://wise.com",
  paymentTypes = {},
  standingOrders = false,
  mapAccount = function(self, row)
    local account = require("yaxi.mapping.account").mapAccount(row, self)
    if not account.accountNumber or not account.accountNumber:find("%S") then
      account.accountNumber = account.iban
    end
    return account
  end,
}
