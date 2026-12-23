-- SPDX-License-Identifier: MIT

local bundled = os.getenv("P08_TEST_BUNDLE") == "1"
if not bundled then
  dofile("tests/mm_env.lua")
  require("yaxi.extension").setup({ apiKeyId = "api-key-integration-test", apiKeySecret = "dGVzdA==" })
end

local assert = require("luassert")
local jwt = require("routex-client.jwt")
local fixture = require("tests.fixtures").TX_SALARY

-- Find the actual client class behind the callbacks in both source and bundle.
-- The bundle has its own require cache, so patching a source module would miss it.
---@param fn function
---@param name string
---@return any
local function upvalue(fn, name)
  local index = 1
  while true do
    local field, value = debug.getupvalue(fn, index)
    if not field then
      error("Callback dependency not found: " .. name)
    end
    if field == name then
      return value
    end
    index = index + 1
  end
end
local session = upvalue(InitializeSession2, "Session")
local client = upvalue(session.new, "RoutexClient")
---@type table<string, fun(...): any>
local callback = {
  initialize = InitializeSession2,
  list = ListAccounts,
  map = MapAccount,
  refresh = RefreshAccount,
  scheduled = FetchScheduledPayments,
  submit = SubmitPayment,
  supports = SupportsBank,
}

local sharedIban = "DE02120300000000202051"
local function row(currency, number, iban)
  return { iban = iban, number = number, currency = currency, displayName = currency, bankCode = "99999999" }
end

local function discover(service, installed)
  assert.is_nil(callback.initialize(ProtocolWebBanking, service, 1, {}, true, {}, "new account"))
  for _, account in ipairs(installed or {}) do
    assert.is_nil(callback.map(account))
  end
  return callback.list({})
end

local function signedResult(routes, data)
  local token = jwt.encode({ exp = os.time() + 600, data = { data = data } }, "test", "HS256")
  return routes:fromJSON({ Result = { token, "c2Vzc2lvbg==", "Y29ubmVjdGlvbg==" } })
end

local function refresh(account, step)
  return callback.refresh(account, 0, nil, step or 1, {})
end

context("P-08 account refresh", function()
  local originals = {}
  local discovered = {} ---@type table[]
  local calls = {} ---@type table[]
  local available = {} ---@type table<string, integer>
  local routes = {} ---@type table<string, any>
  local challenged, failure = false, nil ---@type boolean, string?
  local response, challenge ---@type any, any
  local wise = "YAXI Wise"
  local n26 = "YAXI N26"

  before_each(function()
    for key in pairs(LocalStorage) do
      LocalStorage[key] = nil
    end
    originals, discovered, calls = {}, {}, {}
    available = { EUR = 10, USD = 20, GBP = 30, CHF = 40, AUD = 50, CAD = 60, PLN = 70 }
    challenged, failure = false, nil

    -- Learn the bundle's own response classes through the Session dependencies.
    routes = {
      result = upvalue(session.storeResponse, "Result"),
      dialog = upvalue(session.storeResponse, "Dialog"),
    }
    response = function(data)
      return signedResult(routes.result, data)
    end
    challenge = function()
      return routes.dialog:fromJSON({
        Dialog = {
          context = "Sca",
          message = "Synthetic approval",
          input = {
            Confirmation = { context = "Y29udGV4dA==", pollingDelaySecs = 0 },
          },
        },
      })
    end

    local function stub(name, fn)
      originals[name] = client[name]
      client[name] = fn
    end
    local function balance(ref)
      return response({
        balances = {
          {
            account = ref,
            balances = {
              { amount = tostring(available[ref.currency]), currency = ref.currency, balanceType = "Booked" },
            },
          },
        },
        missingAccounts = {},
      })
    end
    local function transactions(ref)
      local tx = {} ---@type table<string, any>
      for k, v in pairs(fixture) do
        tx[k] = v
      end
      tx.amount = { amount = tostring(available[ref.currency]), currency = ref.currency }
      return response({ tx })
    end
    local function requestAccount(options)
      return jwt.decode(options.ticket, "test", "HS256").data.data.account
    end
    for _, method in ipairs({ "standingOrders", "transfer", "confirmTransfer", "sealedRequest" }) do
      stub(method, function()
        error("Unexpected client call: " .. method, 0)
      end)
    end
    stub("info", function(_, options)
      return { id = options.connectionId, credentials = {} }
    end)
    stub("accounts", function(_, options)
      assert.is_nil(options.filter)
      assert.is_true(options.recurringConsents)
      return response(discovered)
    end)
    local balanceRef, transactionRef
    stub("balances", function(_, options)
      assert.are_equal(1, #options.accounts)
      balanceRef = options.accounts[1]
      calls[#calls + 1] = { "balances", balanceRef }
      if balanceRef.currency == failure then
        error("Unsupported account", 0)
      end
      if challenged then
        return challenge()
      end
      return balance(balanceRef)
    end)
    stub("transactions", function(_, options)
      transactionRef = requestAccount(options)
      calls[#calls + 1] = { "transactions", transactionRef }
      if challenged then
        return challenge()
      end
      return transactions(transactionRef)
    end)
    stub("confirmBalances", function()
      calls[#calls + 1] = { "confirmBalances", balanceRef }
      return balance(balanceRef)
    end)
    stub("confirmTransactions", function()
      calls[#calls + 1] = { "confirmTransactions", transactionRef }
      return transactions(transactionRef)
    end)
  end)

  after_each(function()
    for name, fn in pairs(originals) do
      client[name] = fn
    end
  end)

  test("isolates seven balances and transaction histories across reverse order and cache hits", function()
    for currency in pairs(available) do
      discovered[#discovered + 1] = row(currency, "1234", sharedIban)
    end
    local accounts = discover(wise)
    assert.are_equal(7, #accounts)
    for i = #accounts, 1, -1 do
      local account = accounts[i]
      assert.are_equal(account.currency, account.subAccount)
      local value = refresh(account)
      assert.are_equal(available[account.currency], value.balance)
      assert.are_equal(available[account.currency], value.transactions[1].amount)
    end
    for _, account in ipairs(accounts) do
      assert.are_equal(available[account.currency], refresh(account).balance)
    end
    assert.are_equal(14, #calls)
    for index = 1, #calls, 2 do
      assert.are_same(calls[index][2], (calls[index + 1] or {})[2])
    end
  end)

  test("keeps a previously unqualified identity when adding and reversing currency siblings", function()
    local eur = row("EUR", "1234", sharedIban)
    local gbp = row("GBP", "1234", sharedIban)
    local pln = row("PLN", "1234", sharedIban)
    discovered = { eur }
    local initial = discover(wise)
    assert.is_nil(initial[1].subAccount)
    discovered = { gbp, eur }
    local second = discover(wise, initial)
    assert.are_equal("GBP", second[1].subAccount)
    assert.is_nil(second[2].subAccount)
    discovered = { eur, pln, gbp }
    local third = discover(wise, second)
    assert.is_nil(third[1].subAccount)
    assert.are_equal("PLN", third[2].subAccount)
    assert.are_equal("GBP", third[3].subAccount)
    discovered = { gbp }
    assert.are_equal("GBP", discover(wise, third)[1].subAccount)
  end)

  test("discriminates a new sibling when partial discovery omits the existing one", function()
    discovered = { row("GBP", "00001234", sharedIban) }
    local listed = discover(wise, { { iban = sharedIban, accountNumber = "1234", currency = "EUR" } })
    assert.are_equal(1, #listed)
    assert.are_equal("GBP", listed[1].subAccount)
  end)

  test("routes exact number-only references and isolates missing, duplicate and failed accounts", function()
    local number = row("USD", "BANK-42", nil)
    local dup = row("EUR", "AMBIGUOUS", nil)
    local rejected = row("GBP", "FAILS", nil)
    discovered = { dup, row("CAD", nil, nil), number, dup, rejected }
    local accounts = discover(wise)
    assert.are_equal(2, #accounts)
    assert.matches("Ambiguous", refresh({ accountNumber = dup.number, currency = dup.currency }))
    assert.matches("usable reference", refresh({ currency = "CAD" }))
    assert.are_equal(0, #calls)
    failure = "GBP"
    assert.matches("Unsupported account", refresh(accounts[2]))
    local success = refresh(accounts[1])
    assert.are_equal(20, success.balance)
    assert.are_equal(20, success.transactions[1].amount)
    assert.are_same({ number = "BANK-42", currency = "USD" }, (calls[2] or {})[2])
    assert.are_same((calls[2] or {})[2], (calls[3] or {})[2])
    assert.are_equal(3, #calls)
  end)

  test("keeps both authorization phases attached to their account", function()
    discovered = { row("CHF", "1234", sharedIban), row("GBP", "1234", sharedIban) }
    local accounts = discover(wise)
    challenged = true
    assert.is_true(refresh(accounts[1]).poll)
    assert.matches("No authorization pending", refresh(accounts[2], 2))
    assert.matches("pending account authorization", refresh(accounts[2]))
    assert.is_true(refresh(accounts[1], 2).poll)
    assert.are_equal(40, refresh(accounts[1], 3).balance)
    challenged = false
    assert.are_equal(30, refresh(accounts[2]).balance)
    assert.are_same({
      { "balances", { iban = sharedIban, currency = "CHF" } },
      { "confirmBalances", { iban = sharedIban, currency = "CHF" } },
      { "transactions", { iban = sharedIban, currency = "CHF" } },
      { "confirmTransactions", { iban = sharedIban, currency = "CHF" } },
      { "balances", { iban = sharedIban, currency = "GBP" } },
      { "transactions", { iban = sharedIban, currency = "GBP" } },
    }, calls)
  end)

  test("retains released N26 main and named Space identities through partial rediscovery", function()
    local main = row("EUR", "1234", sharedIban)
    local space = row("EUR", "1235", "DE89370400440532013000")
    space.productName, space.displayName = "Space", "Holiday"
    discovered = { main, space }
    local accounts = discover(n26)
    assert.is_nil(accounts[1].subAccount)
    assert.are_equal("Holiday", accounts[2].subAccount)
    discovered = { main }
    assert.are_equal(1, #discover(n26, accounts))
    assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "refresh"))
    assert.is_nil(callback.map(accounts[2]))
    assert.are_equal("Holiday", accounts[2].subAccount)
    assert.are_equal(10, refresh(accounts[2]).balance)
    assert.are_equal(10, refresh(accounts[1]).balance)
    assert.are_equal(4, #calls)
  end)

  -- Independent review. All external client methods are already stubbed.
  -- N26 is used as a payment-enabled adapter, not as evidence of its live data.
  test("does not advertise transfers for a number-only read account", function()
    discovered = { row("EUR", "BANK-42", nil) }
    local value = refresh(discover(n26)[1])
    assert.are_equal(10, value.balance)
    assert.are_equal(0, #(value.paymentTypes or {}))
  end)

  for _, blank in ipairs({ false, true }) do
    local suffix = blank and "empty" or "absent"
    test("skips standing orders when the new account IBAN is " .. suffix, function()
      discovered = { row("EUR", "BANK-42", nil) }
      local account = discover(n26)[1]
      account.iban = blank and "" or nil
      assert.are_equal(10, refresh(account).balance)
      local attempted = false
      client.standingOrders = function()
        attempted = true
        return response({})
      end
      local result = callback.scheduled(account)
      assert.is_false(attempted)
      assert.is_nil(result)
    end)

    test("refuses a local debtor number when the IBAN is " .. suffix, function()
      discovered = { row("EUR", "BANK-42", nil) }
      local account = discover(n26)[1]
      account.iban = blank and "" or nil
      assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
      local attempted = false
      client.transfer = function()
        attempted = true
        return response({})
      end
      local result = callback.submit(1, account, {
        amount = 1,
        currency = "EUR",
        name = "Synthetic",
        accountNumber = sharedIban,
        type = PaymentTypeTransfer,
      })
      assert.is_false(attempted)
      assert.is_true(type(result) == "string" and #result > 0)
    end)
  end

  test("does not route a number also claimed by an IBAN row in the same currency", function()
    local main = row("EUR", "BANK-42", sharedIban)
    discovered = { main }
    local old = discover(wise)
    discovered = { main, row("EUR", "BANK-42", nil) }
    local listed = discover(wise, old)
    local result = refresh({ accountNumber = "BANK-42", currency = "EUR", iban = "" })
    assert.are_equal(0, #calls)
    assert.is_true(type(result) == "string")
    assert.are_equal(1, #listed)
    assert.are_equal(sharedIban, listed[1].iban)
    assert.are_equal(10, refresh(listed[1]).balance)
  end)

  test("blocks an installed number when partial discovery returns only its IBAN claimant", function()
    local number = row("EUR", "BANK-42", nil)
    local main = row("EUR", "BANK-42", sharedIban)
    local healthy = row("GBP", "BANK-42", nil)
    discovered = { number, healthy }
    local installed = discover(wise)
    assert.are_equal(2, #installed)
    -- Both rows present establish the ambiguity. The installed number is still
    -- reported by MapAccount on the following, partial rediscovery.
    discovered = { number, main, healthy }
    discover(wise, installed)
    assert.matches("Ambiguous", refresh(installed[1]))
    assert.are_equal(0, #calls)
    discovered = { main, healthy }
    local listed = discover(wise, installed)
    assert.are_equal(1, #listed)
    assert.are_equal("GBP", listed[1].currency)
    assert.is_nil(callback.initialize(ProtocolWebBanking, wise, 1, {}, true, {}, "refresh"))
    local denied = refresh(installed[1])
    assert.are_equal(0, #calls)
    assert.matches("Ambiguous", denied)
    assert.are_equal(30, refresh(installed[2]).balance)
    assert.are_equal(2, #calls)
  end)

  test("keeps a number usable when the other owner has a different currency", function()
    discovered = { row("EUR", "BANK-42", sharedIban), row("GBP", "BANK-42", nil) }
    local listed = discover(wise)
    assert.are_equal(2, #listed)
    assert.are_equal(30, refresh({ accountNumber = "BANK-42", currency = "GBP", iban = "" }).balance)
    assert.are_same({ number = "BANK-42", currency = "GBP" }, (calls[1] or {})[2])
  end)

  test("does not reassign an omitted installed currency subaccount to another IBAN", function()
    discovered = { row("CHF", "111", sharedIban), row("GBP", "111", sharedIban) }
    local old = discover(wise)
    assert.are_equal(2, #old)
    discovered = { row("CHF", "111", "DE89370400440532013000"), row("EUR", "222", nil) }
    local listed = discover(wise, old)
    local healthy = false
    for _, account in ipairs(listed) do
      if account.accountNumber == "222" then
        healthy = true
      end
      assert.is_false(account.accountNumber == "111" and account.subAccount == "CHF" and account.iban ~= sharedIban)
    end
    assert.is_true(healthy)
  end)

  test("withholds swapped provider numbers when those host slots belong to other accounts", function()
    local secondIban = "DE89370400440532013000"
    discovered = { row("EUR", "11", sharedIban), row("EUR", "22", secondIban) }
    local old = discover(n26)
    discovered = { row("EUR", "22", sharedIban), row("EUR", "11", secondIban), row("EUR", "33", nil) }
    local listed = discover(n26, old)
    assert.are_equal(1, #listed)
    assert.are_equal("33", listed[1].accountNumber)
  end)

  test("keeps an explicit SinglePayment capability from enabling a number-only account", function()
    local number = row("EUR", sharedIban, nil)
    number.capabilities = { "SinglePayment" }
    discovered = { number }
    local account = discover(n26)[1]
    account.iban = "   "
    local value = refresh(account)
    assert.are_equal(10, value.balance)
    assert.are_same({}, value.paymentTypes)
    assert.is_nil(callback.scheduled(account))
    assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
    assert.matches(
      "debtor IBAN",
      callback.submit(1, account, {
        amount = 1,
        currency = "EUR",
        accountNumber = sharedIban,
        name = "Synthetic",
        type = PaymentTypeTransfer,
      })
    )
  end)

  test("keeps IBAN payments and standing orders with or without account currency", function()
    discovered = { row("EUR", "1234", sharedIban) }
    local account = discover(n26)[1]
    local value = refresh(account)
    assert.are_equal(2, #value.paymentTypes)
    local standingRefs = {}
    client.standingOrders = function(_, options)
      standingRefs[#standingRefs + 1] = jwt.decode(options.ticket, "test", "HS256").data.data.account
      return response({})
    end
    local withoutCurrency = { iban = sharedIban }
    local expected = { { iban = sharedIban, currency = "EUR" }, withoutCurrency }
    assert.is_table(callback.scheduled(account))
    assert.is_table(callback.scheduled(withoutCurrency))
    assert.is_nil(callback.scheduled({ accountNumber = sharedIban, currency = "EUR" }))
    assert.are_same(expected, standingRefs)

    local transferRefs = {}
    client.transfer = function(_, options)
      transferRefs[#transferRefs + 1] = options.debtorAccount
      return response({})
    end
    local payment =
      { amount = 1, currency = "EUR", accountNumber = sharedIban, name = "Synthetic", type = PaymentTypeTransfer }
    for _, debtor in ipairs({ account, withoutCurrency }) do
      assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
      assert.are_equal("accepted", callback.submit(1, debtor, payment).status)
    end
    assert.are_same(expected, transferRefs)
  end)

  test("refuses a currency-less debtor when discovery shows multiple currencies for that IBAN", function()
    discovered = { row("EUR", "1234", sharedIban), row("GBP", "1234", sharedIban) }
    local accounts = discover(n26)
    local payment =
      { amount = 1, currency = "EUR", accountNumber = sharedIban, name = "Synthetic", type = PaymentTypeTransfer }
    local attempts = 0
    client.standingOrders = function()
      attempts = attempts + 1
      return response({})
    end
    assert.are_equal(10, refresh(accounts[1]).balance)
    assert.is_nil(callback.scheduled({ iban = sharedIban }))
    client.transfer = function()
      attempts = attempts + 1
      return response({})
    end
    assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
    assert.matches("Ambiguous", callback.submit(1, { iban = sharedIban }, payment))
    assert.are_equal(0, attempts)
  end)

  test("continues the same bank payment and returns its result without debtor fields", function()
    local payment =
      { amount = 1, currency = "EUR", accountNumber = sharedIban, name = "Synthetic", type = PaymentTypeTransfer }
    local transferTicket
    local transfers, confirms = 0, 0
    client.transfer = function(_, options)
      transfers = transfers + 1
      transferTicket = options.ticket
      assert.are_same({ iban = sharedIban }, options.debtorAccount)
      return challenge()
    end
    client.confirmTransfer = function(_, options)
      confirms = confirms + 1
      assert.are_equal(transferTicket, options.ticket)
      return confirms == 1 and challenge() or response({})
    end
    assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
    local started = callback.submit(1, { iban = sharedIban }, payment)
    assert.is_true(started.poll)
    local polled = callback.submit(1, {}, payment, nil, { "", "", true })
    assert.is_true(polled.poll)
    assert.are_equal(started.orderId, polled.orderId)
    local accepted = callback.submit(2, {}, payment, nil, { "", "", true })
    assert.are_equal("accepted", accepted.status)
    assert.are_equal(started.orderId, accepted.orderId)
    assert.are_same(accepted, callback.submit(3, {}, payment))
    assert.are_equal(1, transfers)
    assert.are_equal(2, confirms)
  end)

  test("rejects an IBAN-shaped number when the payment callback is incomplete or reformatted", function()
    discovered = { row("EUR", sharedIban, nil) }
    discover(n26)
    assert.is_nil(callback.initialize(ProtocolWebBanking, n26, 1, {}, true, {}, "payment"))
    local payment =
      { amount = 1, currency = "EUR", accountNumber = sharedIban, name = "Synthetic", type = PaymentTypeTransfer }
    local attempted = false
    client.transfer = function()
      attempted = true
      return response({})
    end
    for _, account in ipairs({
      { accountNumber = sharedIban },
      { accountNumber = "de02 1203 0000 0000 2020 51", currency = "EUR" },
    }) do
      assert.matches("debtor IBAN", callback.submit(1, account, payment))
    end
    assert.is_false(attempted)
  end)

  test("rejects number aliases in reverse order without misrouting distinct IBANs", function()
    local main = row("EUR", "BANK-42", sharedIban)
    local other = row("EUR", "BANK-42", "DE89370400440532013000")
    discovered = { row("EUR", "BANK-42", nil), other, main, row("GBP", "33", nil) }
    local listed = discover(n26)
    assert.matches("Ambiguous", refresh({ accountNumber = "BANK-42", currency = "EUR" }))
    assert.are_equal(0, #calls)
    assert.are_equal(1, #listed)
    assert.are_equal("33", listed[1].accountNumber)
    for _, iban in ipairs({ main.iban, other.iban }) do
      assert.are_equal(10, refresh({ iban = iban, currency = "EUR" }).balance)
    end
    assert.are_equal(4, #calls)
  end)

  test("rejects an IBAN-bearing balance for an otherwise unambiguous number-only request", function()
    discovered = { row("EUR", "BANK-42", nil) }
    local account = discover(wise)[1]
    local attempted = 0
    client.balances = function()
      attempted = attempted + 1
      return response({
        balances = {
          {
            account = { number = "BANK-42", iban = sharedIban },
            balances = { { amount = "13", currency = "EUR", balanceType = "Booked" } },
          },
        },
      })
    end
    assert.matches("did not provide a balance", refresh(account))
    assert.matches("did not provide a balance", refresh(account))
    assert.are_equal(1, attempted)
    assert.are_equal(0, #calls)
  end)

  test("keeps Wise read-only through its connection configuration", function()
    assert.is_table(callback.supports(ProtocolWebBanking, wise, false, false, false))
    assert.is_false(callback.supports(ProtocolWebBanking, wise, false, false, true))
    assert.is_table(callback.supports(ProtocolWebBanking, n26, false, false, true))
    local account = { iban = sharedIban, currency = "EUR" }
    assert.is_nil(callback.initialize(ProtocolWebBanking, wise, 1, {}, true, {}, "refresh"))
    assert.is_nil(callback.scheduled(account))
    assert.matches(
      "Payments are disabled",
      callback.submit(1, account, { amount = 5, currency = "EUR", type = PaymentTypeTransfer })
    )
    assert.are_equal(0, #calls)
  end)
end)
