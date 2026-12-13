require "test_helper"

class IbkrAccount::ListingExchangeTest < ActiveSupport::TestCase
  class TestHelper
    include IbkrAccount::DataHelpers

    public :listing_mic
  end

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "IBKR Brokerage",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.new(subtype: "brokerage")
    )
    @ibkr_account = @family.ibkr_items.create!(
      name: "IBKR",
      query_id: "QUERY123",
      token: "TOKEN123"
    ).ibkr_accounts.create!(
      name: "Main",
      ibkr_account_id: "U1234567",
      currency: "USD",
      report_date: Date.new(2026, 12, 11)
    )
    @ibkr_account.ensure_account_provider!(@account)
  end

  test "maps listing exchange codes to MICs and leaves unknown ones unmapped" do
    helper = TestHelper.new

    assert_equal "XNAS", helper.listing_mic("listing_exchange" => "NASDAQ")
    assert_equal "XAMS", helper.listing_mic("listing_exchange" => " aeb ")
    assert_equal "XETR", helper.listing_mic("listing_exchange" => "IBIS2")
    assert_equal "XTKS", helper.listing_mic("listing_exchange" => "TSEJ")
    assert_equal "XTSE", helper.listing_mic("listing_exchange" => "TSE")
    assert_nil helper.listing_mic("listing_exchange" => "SMART")
    assert_nil helper.listing_mic({})
  end

  test "a position with a listing exchange creates its security on that venue" do
    sync_positions(position("ADSK", listing_exchange: "NASDAQ"))

    security = Security.find_by!(ticker: "ADSK")
    assert_equal "XNAS", security.exchange_operating_mic
    assert_equal security, holding_for("ADSK").security
  end

  test "a position without a listing exchange creates a MIC-less security as before" do
    sync_positions(position("ADSK"))

    assert_equal [ nil ], Security.where(ticker: "ADSK").pluck(:exchange_operating_mic)
  end

  test "the position lands on the row a trade CSV import created on the same venue" do
    csv_row = Security.create!(ticker: "ADSK", name: "ADSK", exchange_operating_mic: "XNAS")

    sync_positions(position("ADSK", listing_exchange: "NASDAQ"))

    assert_equal 1, Security.where(ticker: "ADSK").count
    assert_equal csv_row, holding_for("ADSK").security
  end

  test "a MIC-less row from an earlier sync takes the listing's MIC instead of gaining a twin" do
    sync_positions(position("ADSK"))
    mic_less = Security.find_by!(ticker: "ADSK")

    sync_positions(position("ADSK", listing_exchange: "NASDAQ"))

    assert_equal 1, Security.where(ticker: "ADSK").count
    assert_equal "XNAS", mic_less.reload.exchange_operating_mic
    assert_equal mic_less, holding_for("ADSK").security
  end

  test "the same symbol on two venues resolves to two securities" do
    sync_positions(
      position("ASML", listing_exchange: "AEB", currency: "EUR", conid: "117902840"),
      position("ASML", listing_exchange: "NASDAQ", currency: "USD", conid: "18082")
    )

    assert_equal %w[XAMS XNAS], Security.where(ticker: "ASML").pluck(:exchange_operating_mic).sort
    assert_equal({ "EUR" => "XAMS", "USD" => "XNAS" },
                 @account.holdings.includes(:security).to_h { |h| [ h.currency, h.security.exchange_operating_mic ] })
  end

  test "a MIC-less row held in another currency stays with that listing" do
    sync_positions(position("ASML", currency: "EUR", conid: "117902840"))
    eur_row = Security.find_by!(ticker: "ASML")

    sync_positions(position("ASML", listing_exchange: "NASDAQ", currency: "USD", conid: "18082"))

    assert_nil eur_row.reload.exchange_operating_mic
    assert_equal [ nil, "XNAS" ], Security.where(ticker: "ASML").order(:created_at).pluck(:exchange_operating_mic)
  end

  test "without a listing exchange the account's held row wins over other rows" do
    held = Security.create!(ticker: "ADSK", name: "ADSK", exchange_operating_mic: "XNAS")
    sync_positions(position("ADSK", listing_exchange: "NASDAQ"))
    Security.create!(ticker: "ADSK", name: "ADSK")

    3.times do
      sync_positions(position("ADSK"))
      assert_equal held, holding_for("ADSK").security
    end
  end

  test "without a listing exchange or a holding, several rows resolve to the same one every time" do
    Security.create!(ticker: "ADSK", name: "ADSK", exchange_operating_mic: "XNYS", offline: true)
    preferred = Security.create!(ticker: "ADSK", name: "ADSK", exchange_operating_mic: "XNAS")

    resolved = 3.times.map do
      IbkrAccount::ActivitiesProcessor.new(@ibkr_account).send(:resolve_security, { "symbol" => "ADSK" })
    end

    assert_equal [ preferred ] * 3, resolved
    assert_equal 2, Security.where(ticker: "ADSK").count
  end

  test "a trade with a listing exchange attaches to the holding's security, never by execution venue" do
    sync_positions(position("ADSK", listing_exchange: "NASDAQ"))
    @ibkr_account.update!(raw_activities_payload: {
      trades: [ trade("ADSK", listing_exchange: "NASDAQ", exchange: "IEX") ],
      cash_transactions: []
    })

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process

    trade = @account.entries.find_by!(external_id: "ibkr_trade_9001").entryable
    assert_equal holding_for("ADSK").security, trade.security
    assert_equal 1, Security.where(ticker: "ADSK").count
  end

  private

    def sync_positions(*rows)
      @ibkr_account.update!(raw_holdings_payload: rows)
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
    end

    def holding_for(ticker)
      @account.holdings.joins(:security).find_by!(securities: { ticker: ticker })
    end

    def position(symbol, listing_exchange: nil, currency: "USD", conid: "265681")
      {
        "asset_category" => "STK",
        "conid" => conid,
        "symbol" => symbol,
        "position" => "10",
        "mark_price" => "230.00",
        "cost_basis_price" => "300.00",
        "currency" => currency,
        "fx_rate_to_base" => "1",
        "report_date" => "2026-12-11",
        "side" => "Long",
        "listing_exchange" => listing_exchange
      }.compact
    end

    def trade(symbol, listing_exchange:, exchange:)
      {
        "asset_category" => "STK",
        "trade_id" => "9001",
        "transaction_id" => "9001a",
        "conid" => "265681",
        "symbol" => symbol,
        "quantity" => "2",
        "trade_price" => "250.00",
        "currency" => "USD",
        "fx_rate_to_base" => "1",
        "buy_sell" => "BUY",
        "trade_date" => "2026-12-01",
        "listing_exchange" => listing_exchange,
        "exchange" => exchange
      }
    end
end
