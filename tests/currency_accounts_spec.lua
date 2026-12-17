-- SPDX-License-Identifier: MIT

dofile("tests/mm_env.lua")

local base64 = require("routex-client.util.base64")
local check = require("luassert")
local StorageKey = require("yaxi.enum").StorageKey
local extension = require("yaxi.extension")
local http = require("routex-client.http")
local json = require("routex-client.vendor.json")
local jwt = require("routex-client.jwt")
local storage = require("yaxi.storage")
local client = require("routex-client").RoutexClient --[[@as table]]

local WISE = "YAXI Wise"
local N26 = "YAXI N26"
local SHARED = "ZZ00SYNTHETIC0001"
local KEY = "currency-test-key"
local SINCE = 1739232000

local function refresh(account, step, credentials)
  return RefreshAccount(account, SINCE, function() end, step or 1, credentials or {})
end

local function init(bank, mode, interactive)
  return InitializeSession2(ProtocolWebBanking, bank, 1, {}, interactive ~= false, {}, mode)
end

local function refreshed(account)
  local response = refresh(account)
  assert(type(response) == "table" and response.transactions, tostring(response))
  return response --[[@as MM.RefreshAccountResponse]]
end

local function listed()
  local accounts = ListAccounts({})
  assert(type(accounts) == "table", tostring(accounts))
  local byCurrency = {}
  for _, account in ipairs(accounts) do
    byCurrency[assert(account.currency)] = account
  end
  return byCurrency, #accounts
end

local function balance(currency, amount)
  return { currency = currency, amount = amount, balanceType = "Booked" }
end

local function reset()
  EndSession()
  for key in pairs(LocalStorage) do
    LocalStorage[key] = nil
  end
end

context("Currency-qualified account callbacks", function()
  local originalInfo, originalRequest, originalSealedRequest
  local accounts, balances, infoCalls
  ---@type boolean
  local interruptBalances
  ---@type { endpoint: string, data: table, claim: table }[]
  local requests

  before_each(function()
    reset()
    accounts, balances, requests, infoCalls, interruptBalances = {}, {}, {}, 0, false
    extension.setup({ apiKeyId = "api-key-offline-test", apiKeySecret = base64.encode(KEY) })
    originalInfo, originalRequest, originalSealedRequest = client.info, client._request, client.sealedRequest
    client.info = function(_, options)
      infoCalls = infoCalls + 1
      return { id = options.connectionId, credentials = { none = true } }
    end
    client.sealedRequest = function()
      return { body = "" }
    end
    local function signedResult(payload, consent)
      local token = jwt.encode({ data = { data = payload } }, KEY, "HS256")
      return http.Response:new(
        200,
        {},
        json.encode({ Result = { token, base64.encode("synthetic-session"), consent and base64.encode(consent) } })
      )
    end
    client._request = function(_, ticket, endpoint, data)
      local claim = jwt.decode(ticket, KEY, "HS256").data
      requests[#requests + 1] = { endpoint = endpoint, data = data, claim = claim }
      if endpoint == "accounts/service" then
        return signedResult(accounts, "synthetic-consent")
      elseif endpoint == "balances/service" and interruptBalances then
        return http.Response:new(
          200,
          {},
          json.encode({
            Redirect = {
              url = "https://bank.example/consent?state=synthetic-state",
              context = base64.encode("synthetic-context"),
            },
          })
        )
      elseif endpoint == "balances/service" or endpoint == "balances/confirmation" then
        return signedResult({ balances = balances, missingAccounts = {} })
      end
      check.are.equal("transactions/service", endpoint)
      local reference = claim.data.account
      return signedResult({
        {
          amount = { amount = "11", currency = reference.currency },
          bookingDate = "2025-02-11",
          transactionId = "synthetic-" .. reference.currency,
          status = "Booked",
        },
      })
    end
  end)

  after_each(function()
    EndSession()
    client.info, client._request, client.sealedRequest = originalInfo, originalRequest, originalSealedRequest
  end)

  test("keeps shared IBANs and local numbers separate across discovery order and repeat refresh", function()
    local eur = { iban = SHARED, currency = "EUR" }
    local gbp = { iban = SHARED, currency = "GBP" }
    local aud = { number = "004821", currency = "AUD" }
    local cad = { number = "004821", currency = "CAD" }
    accounts = { eur, gbp, aud, cad }
    check.is_nil(init(WISE, "new account"))
    check.is_nil(assert(requests[1]).data.filter)
    local forward, count = listed()
    check.are.equal(4, count)
    check.are.equal("EUR", forward.EUR.subAccount)
    check.are.equal("GBP", forward.GBP.subAccount)
    check.are.equal(SHARED, forward.GBP.accountNumber)
    check.are.equal("004821", forward.CAD.accountNumber)
    check.are.equal("CAD", forward.CAD.subAccount)
    check.is_nil(forward.CAD.iban)

    reset()
    accounts = { cad, aud, gbp, eur }
    check.is_nil(init(WISE, "new account"))
    local reverse = listed()
    check.are.same(forward, reverse)
    EndSession()
    requests = {}
    balances = {
      { account = { iban = SHARED }, balances = { balance("GBP", "34"), balance("EUR", "12") } },
      { account = { number = "004821", currency = "AUD" }, balances = { balance("CAD", "999"), balance("AUD", "56") } },
      { account = { number = "004821" }, balances = { balance("CAD", "78") } },
    }
    check.is_nil(init(WISE, "refresh"))
    local failure = refresh({ iban = SHARED, currency = "EUR", subAccount = "GBP" })
    assert(type(failure) == "string")
    check.matches("unambiguous reference", failure)
    check.are.equal(0, #requests)

    -- MoneyMoney can supply the IBAN as the displayed account number.
    reverse.EUR.iban = nil
    reverse.EUR.accountNumber = "zz00 synthetic0001"
    local first = {}
    for index, currency in ipairs({ "CAD", "EUR", "AUD", "GBP" }) do
      local account = assert(reverse[currency])
      local outcome = refreshed(account)
      first[currency] = outcome
      check.are.equal(({ CAD = 78, EUR = 12, AUD = 56, GBP = 34 })[currency], outcome.balance)
      check.are.same({}, outcome.paymentTypes)
      check.are.equal("synthetic-" .. currency, assert(assert(outcome.transactions)[1]).transactionId)
      local reference = assert(requests[index + 1]).claim.data.account
      check.are.same(
        (currency == "EUR" or currency == "GBP") and { iban = SHARED, currency = currency }
          or { number = "004821", currency = currency },
        reference
      )
      check.are.same(outcome, refreshed(account))
    end
    check.are.equal(5, #requests)
    check.are.equal(4, #assert(requests[1]).data.accounts)
    EndSession()
    check.is_nil(init(WISE, "refresh", false))
    check.are.same(first.EUR, refreshed(reverse.EUR))
    check.are.equal(7, #requests)
    check.is_nil(assert(requests[6]).data.credentials)
    check.are.equal("synthetic-consent", base64.decode(assert(requests[7]).data.connectionData))
  end)

  test("preserves an installed identity when a sibling appears, disappears and returns", function()
    local gbp = { iban = SHARED, number = "00042", currency = "GBP", bankCode = "new-code" }
    local chf = { iban = SHARED, number = "00042", currency = "CHF" }
    local installed =
      { iban = SHARED, accountNumber = "00042", subAccount = "", currency = "GBP", bankCode = "old-code" }
    ---@type MM.Account?
    local sibling
    for _, rows in ipairs({ { chf, gbp }, { gbp }, { gbp, chf } }) do
      accounts = rows
      check.is_nil(init(WISE, "new account"))
      check.is_nil(MapAccount(installed))
      if sibling then
        check.is_nil(MapAccount(sibling))
      end
      local mapped, count = listed()
      check.are.equal(#rows, count)
      check.are.same(installed, mapped.GBP)
      if #rows == 2 then
        check.are.equal("CHF", mapped.CHF.subAccount)
        if sibling then
          check.are.same(sibling, mapped.CHF)
        end
        sibling = mapped.CHF
      else
        check.is_nil(mapped.CHF)
      end
      EndSession()
    end
  end)

  test("refreshes a released IBAN account with one effective currency-qualified request", function()
    local account = { iban = SHARED, accountNumber = "00042", currency = "EUR" }
    LocalStorage[StorageKey.Accounts] = { { iban = SHARED } }
    LocalStorage[StorageKey.AccountsData] = { [SHARED] = { displayName = "Released account", currency = "EUR" } }
    balances = { { account = { iban = SHARED }, balances = { balance("EUR", "12") } } }

    check.is_nil(init(N26, "refresh"))
    local remapped = MapAccount(account)
    assert(type(remapped) == "table")
    check.are.equal("Released account", remapped.name)
    check.are.equal("00042", remapped.accountNumber)
    check.are.equal(12, refreshed(account).balance)
    local reference = { iban = SHARED, currency = "EUR" }
    check.are.same({ reference }, assert(requests[1]).data.accounts)
    check.are.same(reference, assert(requests[2]).claim.data.account)
  end)

  test("guides an experimental Wise upgrade through rediscovery without changing the installed identity", function()
    local row = { iban = SHARED, number = "00042", currency = "CHF" }
    local installed = { iban = SHARED, accountNumber = "00042", subAccount = "", bankCode = "old", currency = "CHF" }
    LocalStorage[StorageKey.AccountsData] = { rows = { row } }
    check.is_nil(init(WISE, "refresh"))
    check.are.equal(
      "Please choose 'Look for New Accounts' for your YAXI Wise connection, then refresh again.",
      refresh(installed)
    )
    check.are.equal(0, #requests)
    EndSession()

    accounts = { row }
    check.is_nil(init(WISE, "new account"))
    check.is_nil(MapAccount(installed))
    local mapped = listed()
    check.are.same(installed, mapped.CHF)
    EndSession()

    balances = { { account = { iban = SHARED }, balances = { balance("CHF", "24") } } }
    check.is_nil(init(WISE, "refresh"))
    check.are.equal(24, refreshed(installed).balance)
    check.are.same({ iban = SHARED, currency = "CHF" }, assert(requests[3]).claim.data.account)
  end)

  test("refreshes an omitted released N26 Space individually while enforcing scoped ambiguity", function()
    local main = { iban = SHARED, number = "00042", currency = "EUR" }
    local space = { iban = "ZZ00SYNTHETIC0002", number = "00043", currency = "EUR", productName = "Space" }
    local mainReference = { iban = main.iban, currency = main.currency }
    local spaceReference = { iban = space.iban, currency = space.currency }
    local installedMain = { iban = main.iban, accountNumber = main.number, currency = "EUR" }
    local installedSpace = { iban = space.iban, accountNumber = space.number, currency = "EUR", subAccount = "Holiday" }
    LocalStorage[StorageKey.Accounts] = { mainReference, spaceReference }
    LocalStorage[StorageKey.AccountsData] = { [main.iban] = main, [space.iban] = space }
    balances = {
      { account = mainReference, balances = { balance("EUR", "15") } },
      { account = spaceReference, balances = { balance("EUR", "24") } },
    }

    accounts = { main }
    check.is_nil(init(N26, "new account"))
    check.is_nil(MapAccount(installedMain))
    check.is_nil(MapAccount(installedSpace))
    local mapped, count = listed()
    check.are.equal(1, count)
    check.are.same(installedMain, mapped.EUR)
    EndSession()

    check.is_nil(init(N26, "refresh"))
    local mappedSpace = MapAccount(installedSpace)
    assert(type(mappedSpace) == "table")
    check.are.equal("Holiday", mappedSpace.subAccount)
    check.are.equal(15, refreshed(installedMain).balance)
    check.are.same({ mainReference }, assert(requests[2]).data.accounts)
    check.are.equal(24, refreshed(installedSpace).balance)
    check.are.same({ spaceReference }, assert(requests[4]).data.accounts)
    check.are.same(spaceReference, assert(requests[5]).claim.data.account)
    EndSession()

    for _, response in ipairs({ { main, space, space }, { main } }) do
      accounts = response
      check.is_nil(init(N26, "new account"))
      check.is_nil(MapAccount(installedMain))
      check.is_nil(MapAccount(installedSpace))
      local offered = ListAccounts({})
      check.are.same({ installedMain }, offered)
      EndSession()

      check.is_nil(init(N26, "refresh"))
      local before = #requests
      check.are.equal("YAXI could not resolve an unambiguous reference for this account.", refresh(installedSpace))
      check.are.equal(before, #requests)
      EndSession()
    end

    accounts = { main, space }
    check.is_nil(init(N26, "new account"))
    check.is_nil(MapAccount(installedMain))
    check.is_nil(MapAccount(installedSpace))
    check.are.same({ installedMain, installedSpace }, (ListAccounts({})))
    EndSession()
    check.is_nil(init(N26, "refresh"))
    check.are.equal(24, refreshed(installedSpace).balance)
  end)

  test("isolates Wise then N26 discovery, balance batches and refresh history in shared storage", function()
    local iban, localNumber = { iban = SHARED, currency = "EUR" }, { number = "004821", currency = "AUD" }
    accounts = { iban, localNumber }
    check.is_nil(init(WISE, "new account"))
    local wiseAccounts = listed()
    EndSession()
    accounts = { { iban = SHARED, number = "00123", currency = "EUR" } }
    check.is_nil(init(N26, "new account"))
    local n26Accounts = listed()
    EndSession()

    balances = {
      { account = iban, balances = { balance("EUR", "15") } },
      { account = localNumber, balances = { balance("AUD", "24") } },
    }
    check.is_nil(init(WISE, "refresh"))
    check.are.equal(15, refreshed(wiseAccounts.EUR).balance)
    check.are.equal(24, refreshed(wiseAccounts.AUD).balance)
    check.are.same({ iban, localNumber }, assert(requests[3]).data.accounts)
    EndSession()

    balances = { { account = iban, balances = { balance("EUR", "33") } } }
    check.is_nil(init(N26, "refresh"))
    check.are.equal(33, refreshed(n26Accounts.EUR).balance)
    check.are.same({ iban }, assert(requests[6]).data.accounts)
    check.are.equal("2025-02-11", assert(requests[7]).claim.data.range.from)
  end)

  test("allows fresh Wise discovery with unrelated legacy data or stale Wise references", function()
    LocalStorage[StorageKey.Accounts] = { { iban = SHARED, currency = "EUR" } }
    LocalStorage[StorageKey.AccountsData] = { [SHARED] = { currency = "EUR" } }
    LocalStorage[StorageKey.LastRefresh] = { [SHARED] = os.time() }
    accounts = { { iban = SHARED, currency = "EUR" } }
    check.is_nil(init(N26, "new account"))
    listed()
    EndSession()

    accounts = { { number = "004821", currency = "AUD" } }
    check.is_nil(init(WISE, "new account"))
    local prior = listed()
    EndSession()

    accounts = { { number = "005123", currency = "GBP" } }
    check.is_nil(init(WISE, "new account"))
    local replacement = listed()
    check.are.equal("005123", replacement.GBP.accountNumber)
    EndSession()

    accounts = { { number = "004821", currency = "CAD" }, { number = "004821", currency = "AUD" } }
    check.is_nil(init(WISE, "new account"))
    local failure = ListAccounts({})
    assert(type(failure) == "string")
    check.matches("did not supply the existing accounts", failure)
    check.is_nil(MapAccount(prior.AUD))
    local paired = listed()
    check.are.same(prior.AUD, paired.AUD)
    check.are.equal("CAD", paired.CAD.subAccount)
  end)

  test("keeps the last usable references when discovery returns an empty response", function()
    local row = { number = "004821", currency = "AUD" }
    accounts = { row }
    check.is_nil(init(WISE, "new account"))
    local installed = listed()
    EndSession()

    accounts = {}
    check.is_nil(init(WISE, "new account"))
    check.is_nil(MapAccount(installed.AUD))
    check.are.equal("YAXI did not supply any unambiguous accounts.", ListAccounts({}))
    EndSession()

    balances = { { account = row, balances = { balance("AUD", "24") } } }
    check.is_nil(init(WISE, "refresh"))
    check.are.equal(24, refreshed(installed.AUD).balance)
  end)

  for _, status in ipairs({ "Blocked", "Terminated" }) do
    test("withholds a Wise reference marked " .. status .. " until it is rediscovered as available", function()
      local chf = { iban = SHARED, currency = "CHF", status = "Available" }
      local gbp = { iban = SHARED, currency = "GBP", status = "Available" }
      local aud = { number = "004821", currency = "AUD" }
      accounts = { chf, gbp, aud }
      check.is_nil(init(WISE, "new account"))
      local installed = listed()
      EndSession()

      accounts = { { iban = SHARED, currency = "CHF", status = status } }
      check.is_nil(init(WISE, "new account"))
      check.is_nil(MapAccount(installed.CHF))
      check.are.equal("YAXI did not supply any unambiguous accounts.", ListAccounts({}))
      EndSession()

      balances = {
        { account = { iban = SHARED }, balances = { balance("CHF", "91"), balance("GBP", "33") } },
        { account = aud, balances = { balance("AUD", "24") } },
      }
      check.is_nil(init(WISE, "refresh"))
      check.are.equal("YAXI could not resolve an unambiguous reference for this account.", refresh(installed.CHF))
      check.are.equal(2, #requests)
      check.are.equal(33, refreshed(installed.GBP).balance)
      check.are.equal(24, refreshed(installed.AUD).balance)
      check.are.same({ { iban = SHARED, currency = "GBP" }, aud }, assert(requests[3]).data.accounts)
      EndSession()

      accounts = { chf, gbp, aud }
      check.is_nil(init(WISE, "new account"))
      for _, account in pairs(installed) do
        check.is_nil(MapAccount(account))
      end
      local recovered = listed()
      check.are.same(installed, recovered)
      EndSession()
      check.is_nil(init(WISE, "refresh"))
      check.are.equal(91, refreshed(installed.CHF).balance)
    end)
  end

  test(
    "lets an explicit Wise restriction win over a conflicting available row even when rediscovery is refused",
    function()
      local chf = { iban = SHARED, currency = "CHF", status = "Available" }
      local gbp = { iban = SHARED, currency = "GBP", status = "Available" }
      local blocked = { iban = SHARED, currency = "CHF", status = "Blocked" }
      accounts = { chf, gbp }
      check.is_nil(init(WISE, "new account"))
      local installed = listed()
      EndSession()

      accounts = { chf, blocked, gbp }
      check.is_nil(init(WISE, "new account"))
      check.are.equal("MoneyMoney did not supply the existing accounts for rediscovery.", ListAccounts({}))
      EndSession()

      balances = { { account = { iban = SHARED }, balances = { balance("CHF", "91"), balance("GBP", "33") } } }
      check.is_nil(init(WISE, "refresh"))
      check.are.equal("YAXI could not resolve an unambiguous reference for this account.", refresh(installed.CHF))
      check.are.equal(33, refreshed(installed.GBP).balance)
      check.are.same({ { iban = SHARED, currency = "GBP" } }, assert(requests[3]).data.accounts)
      EndSession()

      accounts = { blocked, gbp, chf }
      check.is_nil(init(WISE, "new account"))
      check.is_nil(MapAccount(installed.CHF))
      check.is_nil(MapAccount(installed.GBP))
      check.are.same({ installed.GBP }, (ListAccounts({})))
      EndSession()

      accounts = { chf, gbp }
      check.is_nil(init(WISE, "new account"))
      check.are.equal("MoneyMoney did not supply the existing accounts for rediscovery.", ListAccounts({}))
      EndSession()
      check.is_nil(init(WISE, "refresh"))
      check.are.equal(91, refreshed(installed.CHF).balance)
    end
  )

  test("withholds an observed ambiguous reference while retaining unrelated usable references", function()
    local gbp = { number = "004821", currency = "GBP" }
    local cad = { number = "008123", currency = "CAD" }
    accounts = { gbp, cad }
    check.is_nil(init(WISE, "new account"))
    local installed = listed()
    EndSession()

    accounts = { gbp, gbp }
    check.is_nil(init(WISE, "new account"))
    check.is_nil(MapAccount(installed.GBP))
    check.is_nil(MapAccount(installed.CAD))
    local failure = ListAccounts({})
    assert(type(failure) == "string")
    check.matches("any unambiguous accounts", failure)
    EndSession()

    balances = { { account = cad, balances = { balance("CAD", "33") } } }
    check.is_nil(init(WISE, "refresh"))
    local blocked = refresh(installed.GBP)
    assert(type(blocked) == "string")
    check.matches("unambiguous reference", blocked)
    check.are.equal(2, #requests)
    check.are.equal(33, refreshed(installed.CAD).balance)
    check.are.same({ cad }, assert(requests[3]).data.accounts)
  end)

  test("retains prior associations when an account disappears and another fails mapping", function()
    local connection = require("yaxi.connections.n26")
    local active = { iban = SHARED, currency = "EUR" }
    local missing = { iban = "ZZ00SYNTHETIC0002", currency = "GBP" }
    local unmapped = { iban = "ZZ00SYNTHETIC0003", currency = "CAD", productName = "Space" }
    accounts = { active, missing, unmapped }
    check.is_nil(init(N26, "new account"))
    local installed = listed()
    EndSession()

    -- The N26 mapper expects a string product name.
    accounts = { active, { iban = unmapped.iban, currency = "CAD", productName = 42 } }
    check.is_nil(init(N26, "new account"))
    check.is_nil(MapAccount(installed.EUR))
    local mapped, count = listed()
    check.are.equal(1, count)
    check.are.same(installed.EUR, mapped.EUR)
    local stored, unavailable = storage.getAccountRows(connection.id)
    check.are.same({ active, missing, unmapped }, stored)
    check.are.same({ ["iban:GBP:" .. missing.iban] = true, ["iban:CAD:" .. unmapped.iban] = true }, unavailable)
    EndSession()

    balances = { { account = active, balances = { balance("EUR", "24") } } }
    check.is_nil(init(N26, "refresh"))
    for _, account in ipairs({ installed.CAD, installed.GBP }) do
      local blocked = refresh(account)
      assert(type(blocked) == "string")
      check.matches("unambiguous reference", blocked)
    end
    check.are.equal(2, #requests)
    check.are.equal(24, refreshed(installed.EUR).balance)
    check.are.same({ active }, assert(requests[3]).data.accounts)
    EndSession()

    accounts = { unmapped, active, missing }
    check.is_nil(init(N26, "new account"))
    for _, account in pairs(installed) do
      check.is_nil(MapAccount(account))
    end
    local remapped = listed()
    check.are.same(installed, remapped)
    local _, recovered = storage.getAccountRows(connection.id)
    check.are.same({}, recovered)
    EndSession()

    balances = { { account = missing, balances = { balance("GBP", "33") } } }
    check.is_nil(init(N26, "refresh"))
    check.are.equal(33, refreshed(installed.GBP).balance)
  end)

  test("preserves a routable N26 Space and rejects a shared provider reference without fetching it", function()
    local space = { iban = SHARED, number = "00042", name = "Renamed", productName = "Space", currency = "EUR" }
    local installed =
      { iban = SHARED, accountNumber = "00042", subAccount = "Holiday", currency = "EUR", bankCode = "old" }
    local ambiguous = { iban = "ZZ00AMBIGUOUS", number = "00077", currency = "EUR" }
    accounts = { space, ambiguous, { iban = ambiguous.iban, number = "00078", currency = "EUR" } }
    check.is_nil(init(N26, "new account"))
    check.is_table(assert(requests[1]).data.filter)
    check.is_nil(MapAccount(installed))
    local mapped, count = listed()
    check.are.equal(1, count)
    check.are.same(installed, mapped.EUR)
    EndSession()

    balances = { { account = { iban = SHARED }, balances = { balance("EUR", "12") } } }
    check.is_nil(init(N26, "refresh"))
    local remapped = MapAccount(installed)
    assert(type(remapped) == "table")
    check.are.equal("Holiday", remapped.subAccount)
    check.are.equal("Renamed", remapped.name)
    local failure =
      refresh({ iban = ambiguous.iban, accountNumber = "00077", subAccount = "Space A", currency = "EUR" })
    assert(type(failure) == "string")
    check.matches("unambiguous reference", failure)
    check.are.equal(1, #requests)
    check.are.equal(12, refreshed(installed).balance)
    check.are.same({ { iban = SHARED, currency = "EUR" } }, assert(requests[2]).data.accounts)
    check.is_true(#GetTanMethods({ bic = "NTSBDEB1" }) > 0)
  end)

  test("resumes a balance challenge for the same account and keeps Wise payments disabled", function()
    local account = { accountNumber = "004821", currency = "AUD" }
    check.is_false(SupportsBank(ProtocolWebBanking, WISE, false, false, true))
    check.are.equal("Payments are disabled for this bank connection.", init(WISE, "payment"))
    check.are.equal(0, infoCalls)
    accounts = { { number = account.accountNumber, currency = "AUD" } }
    check.is_nil(init(WISE, "new account"))
    listed()
    EndSession()

    balances = { { account = { number = account.accountNumber }, balances = { balance("AUD", "24") } } }
    check.is_nil(init(WISE, "refresh"))
    check.is_nil(FetchScheduledPayments(account))
    local payment = { type = PaymentTypeTransfer, amount = 1, currency = "AUD" }
    check.are.equal(
      "Payments are disabled for this bank connection.",
      SubmitPayment(1, account, payment, { name = "Synthetic TAN" }, {})
    )
    interruptBalances = true
    local challenge = refresh(account)
    assert(type(challenge) == "table")
    check.are.equal("synthetic-state", challenge.state)
    local response = refresh(account, 2, { "synthetic-code", "", false })
    assert(type(response) == "table" and response.transactions, tostring(response))
    check.are.equal(24, response.balance)
    check.are.equal("balances/confirmation", assert(requests[3]).endpoint)
    check.are.equal("transactions/service", assert(requests[4]).endpoint)
    check.are.same({ number = "004821", currency = "AUD" }, assert(requests[4]).claim.data.account)
  end)
end)
