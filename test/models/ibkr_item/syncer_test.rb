require "test_helper"

class IbkrItem::SyncerTest < ActiveSupport::TestCase
  fixtures :families, :ibkr_items

  setup do
    @ibkr_item = ibkr_items(:configured_item)
  end

  test "perform_sync records a single auth error when credentials are missing" do
    @ibkr_item.update!(token: nil)
    syncer = IbkrItem::Syncer.new(@ibkr_item)
    sync = @ibkr_item.syncs.create!

    error = assert_raises(Provider::IbkrFlex::ConfigurationError) do
      syncer.perform_sync(sync)
    end

    assert_equal "IBKR credentials are missing.", error.message
    assert_equal "requires_update", @ibkr_item.reload.status

    stats = sync.reload.sync_stats
    assert_equal 1, stats["total_errors"]
    assert_equal [ { "message" => "IBKR credentials are missing.", "category" => "auth_error" } ], stats["errors"]
  end

  test "a clean sync records no errors" do
    IbkrAccount::Processor.any_instance.stubs(:process).returns(true)
    sync = linked_sync(import_result: { success: true, skipped_history_rows: [], skipped_history_windows: [] })

    assert_equal 0, sync.reload.sync_stats["total_errors"].to_i
  end

  test "an account that did not import in full is reported by its IBKR id and name" do
    IbkrAccount::Processor.any_instance.stubs(:process).returns(false)

    errors = linked_sync.reload.sync_stats["errors"]

    assert_equal [ { "name" => "Retirement IBKR", "message" => "IBKR account U7654321 did not import in full", "category" => "partial_import" } ], errors
  end

  test "an account whose processing reported nothing is not taken as complete" do
    IbkrAccount::Processor.any_instance.stubs(:process).returns(nil)

    assert_equal [ "partial_import" ], linked_sync.reload.sync_stats["errors"].map { |error| error["category"] }
  end

  test "an account whose processing raised is reported as a sync error" do
    IbkrAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")

    errors = linked_sync.reload.sync_stats["errors"]

    assert_equal [ "sync_error" ], errors.map { |error| error["category"] }
    assert_includes errors.first["message"], "U7654321 failed to process: boom"
  end

  test "history the import gave up on is reported, naming at most ten rows" do
    IbkrAccount::Processor.any_instance.stubs(:process).returns(true)
    rows = (1..12).map { |n| "trade #{n}" }
    sync = linked_sync(import_result: {
      success: true,
      skipped_history_rows: [ { ibkr_account_id: "U7654321", failed_rows: rows } ],
      skipped_history_windows: [ { ibkr_account_id: "U7654321", from: "2024-05-08", to: "2025-05-07" } ]
    })

    messages = sync.reload.sync_stats["errors"].map { |error| error["message"] }

    assert_equal [
      "IBKR account U7654321 history rows skipped: #{rows.first(10).join(", ")} (+2 more)",
      "IBKR account U7654321 history from 2024-05-08 to 2025-05-07 skipped: the statement could not be read"
    ], messages
  end

  test "an account sync that could not be scheduled is reported" do
    IbkrAccount::Processor.any_instance.stubs(:process).returns(true)
    sync = linked_sync(schedule_results: [ { account_id: "x", success: false, error: "queue down" } ])

    assert_equal [ "IBKR account sync could not be scheduled: queue down" ], sync.reload.sync_stats["errors"].map { |error| error["message"] }
  end

  private

    def linked_sync(import_result: nil, schedule_results: [])
      account = @ibkr_item.family.accounts.create!(name: "IBKR", balance: 0, cash_balance: 0, currency: "USD",
                                                   accountable: Investment.new(subtype: "brokerage"))
      ibkr_account = ibkr_accounts(:secondary_account)
      ibkr_account.ensure_account_provider!(account)
      @ibkr_item.stubs(:import_latest_ibkr_data).returns(import_result)
      @ibkr_item.stubs(:schedule_account_syncs).returns(schedule_results)
      sync = @ibkr_item.syncs.create!
      IbkrItem::Syncer.new(@ibkr_item).perform_sync(sync)
      sync
    end
end
