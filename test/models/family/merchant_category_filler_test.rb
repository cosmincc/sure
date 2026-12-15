require "test_helper"

class Family::MerchantCategoryFillerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = Family.create!(name: "Merchant category family")
    @account = @family.accounts.create!(name: "Merchant category", balance: 0, currency: "USD", accountable: Depository.new)
    @shop = @family.merchants.create!(name: "Acme Apparel")
    @clothing = @family.categories.create!(name: "Clothing")
    @gifts = @family.categories.create!(name: "Gifts")
  end

  def transaction(name = "Card payment", **attributes)
    create_transaction(account: @account, name: name, **attributes).transaction
  end

  def fill(*transactions)
    Family::MerchantCategoryFiller.new(@family).fill(transactions.map(&:id))
  end

  test "gives a refund the category of the merchant's purchases, as a merchant_category enrichment" do
    2.times { transaction(merchant: @shop, category: @clothing, amount: 80) }
    refund = transaction("JANE DOE", merchant: @shop, amount: -40)

    assert_equal 1, fill(refund)
    assert_equal @clothing, refund.reload.category
    assert_equal "merchant_category", refund.data_enrichments.find_by(attribute_name: "category_id").source
  end

  test "needs two examples, at least 80% of them in one category" do
    transaction(merchant: @shop, category: @clothing)
    missing = transaction(merchant: @shop)

    assert_equal 0, fill(missing)

    3.times { transaction(merchant: @shop, category: @clothing) }
    transaction(merchant: @shop, category: @gifts)
    assert_equal 1, fill(missing), "4 of 5 is dominant"

    missing.reload.update!(category: nil)
    transaction(merchant: @shop, category: @gifts)
    assert_equal 0, fill(missing), "4 of 6 is not"
    assert_nil missing.reload.category_id
  end

  test "leaves locked, categorized, excluded, transfer and merchantless transactions alone" do
    2.times { transaction(merchant: @shop, category: @clothing) }

    locked = transaction(merchant: @shop).tap { |t| t.lock_attr!(:category_id) }
    categorized = transaction(merchant: @shop, category: @clothing)
    excluded = transaction(merchant: @shop, excluded: true)
    transfer = transaction(merchant: @shop, kind: "funds_movement")
    merchantless = transaction

    assert_equal 0, fill(locked, categorized, excluded, transfer, merchantless)
    [ locked, excluded, transfer, merchantless ].each { |t| assert_nil t.reload.category_id }
    assert_equal @clothing, categorized.reload.category
  end

  test "a manual change ends its claim, so changing back makes it history" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    filled = transaction(merchant: @shop)
    assert_equal 1, fill(filled)

    filled.reload.update!(category: @gifts)
    filled.reload.update!(category: @clothing)

    assert_not_includes @family.transactions.where(Transaction.category_from_sql("merchant_category")), filled
  end

  test "skips a transaction or entry deleted after its batch was loaded" do
    2.times { transaction(merchant: @shop, category: @clothing) }

    [ Transaction, Entry ].each do |deleted|
      targets = Array.new(2) { transaction(merchant: @shop) }
      # The batch is loaded by the time the first fill is written.
      delete_other = ->(*, payload) do
        next unless payload[:sql].start_with?('UPDATE "transactions"')

        other = Transaction.where(id: targets.map(&:id), category_id: nil)
        deleted == Entry ? Entry.where(entryable_type: "Transaction", entryable_id: other.select(:id)).delete_all : other.delete_all
      end

      filled = ActiveSupport::Notifications.subscribed(delete_other, "sql.active_record") { fill(*targets) }
      assert_equal 1, filled, "#{deleted} deleted"
    end
  end

  test "a refill restarts the grace period of its own label" do
    2.times { transaction(merchant: @shop, category: @clothing, date: 1.year.ago.to_date) }
    refilled = transaction(merchant: @shop)
    assert_equal 1, fill(refilled)

    travel 100.days do
      refilled.reload.update!(category: nil)
      assert_equal 1, fill(refilled)
      assert_includes @family.transactions.where(Transaction.category_from_sql("merchant_category", since: 1.day.ago)), refilled
    end
  end

  test "excluded and transfer transactions don't count as history" do
    transaction(merchant: @shop, category: @clothing, excluded: true)
    transaction(merchant: @shop, category: @clothing, kind: "funds_movement")
    transaction(merchant: @shop, category: @clothing)

    assert_equal 0, fill(transaction(merchant: @shop))
  end

  test "its own recent labels don't count until locked" do
    own = Array.new(2) { transaction(merchant: @shop).tap { |t| t.enrich_attribute(:category_id, @gifts.id, source: "merchant_category") } }
    missing = transaction(merchant: @shop)

    assert_equal 0, fill(missing)

    own.each { |t| t.lock_attr!(:category_id) }
    assert_equal 1, fill(missing)
    assert_equal @gifts, missing.reload.category
  end

  test "its own labels count once the grace period is over" do
    2.times { transaction(merchant: @shop).enrich_attribute(:category_id, @gifts.id, source: "merchant_category") }
    missing = transaction(merchant: @shop)

    travel 89.days do
      assert_equal 0, fill(missing)
    end
    travel 91.days do
      assert_equal 1, fill(missing)
      assert_equal @gifts, missing.reload.category
    end
  end

  test "neither learns from nor fills another family's transactions" do
    other_family = Family.create!(name: "Other family")
    other_account = other_family.accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    other_category = other_family.categories.create!(name: "Clothing")
    shop = ProviderMerchant.create!(name: "Shared shop", source: "plaid")
    2.times { create_transaction(account: other_account, merchant: shop, category: other_category) }
    theirs = create_transaction(account: other_account, merchant: shop).transaction
    ours = transaction(merchant: shop)

    assert_equal 0, fill(ours, theirs), "their history isn't ours"

    2.times { transaction(merchant: shop, category: @clothing) }
    assert_equal 1, fill(ours, theirs)
    assert_equal @clothing, ours.reload.category
    assert_nil theirs.reload.category_id
  end

  test "the family fills only the uncategorized transactions in scope" do
    2.times { transaction(merchant: @shop, category: @clothing) }
    missing = transaction(merchant: @shop)
    elsewhere = transaction(merchant: @shop)
    locked = transaction(merchant: @shop).tap { |t| t.lock_attr!(:category_id) }
    transfer = transaction(merchant: @shop, kind: "funds_movement")
    DebugLogEntry.expects(:capture).with { |args| args[:metadata] == { requested_count: 1, filled_count: 1 } }

    assert_equal 1, @family.fill_merchant_categories(@family.transactions.where(id: [ missing.id, locked.id, transfer.id ]))
    assert_equal @clothing, missing.reload.category
    assert_nil elsewhere.reload.category_id
  end
end
