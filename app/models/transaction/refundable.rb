# A transaction's side of a Refund: the incoming refund (inflow) or the
# purchase it refunds (outflow). See Refund.
module Transaction::Refundable
  extend ActiveSupport::Concern

  included do
    has_one :refund_as_inflow, class_name: "Refund", foreign_key: "inflow_transaction_id", inverse_of: :inflow_transaction, dependent: :destroy
    has_many :refunds_as_outflow, class_name: "Refund", foreign_key: "outflow_transaction_id", inverse_of: :outflow_transaction, dependent: :destroy

    # Reports count a confirmed refund through its purchase, never on its own.
    scope :excluding_confirmed_refunds, -> { where.not(id: Refund.confirmed.select(:inflow_transaction_id)) }

    # A link to a transfer leg means nothing, so a sync or edit that turns
    # either side into one drops the link (see #release_refund_links!).
    after_save -> { release_refund_links!(reason: "became_transfer") }, if: -> { saved_change_to_kind? && transfer? }

    # A confirmed refund carries its purchase's category (Refund#copy_purchase_category).
    after_save :copy_category_to_refunds, if: :saved_change_to_category_id?
  end

  # A confirmed refund's category is its purchase's, shown read-only, the way
  # a transfer's inflow leg shows its outflow's.
  def category_set_on_refunded_purchase?
    refund?
  end

  # True for a confirmed refund of a purchase.
  def refund?
    refund_as_inflow&.confirmed? || false
  end

  # True when this transaction is either side of a refund link, pending or
  # confirmed.
  def refund_linked?
    refund_as_inflow.present? || refunds_as_outflow.any?
  end

  # True for a purchase with at least one confirmed refund.
  def refunded?
    refunds_as_outflow.any?(&:confirmed?)
  end

  # Why this transaction can't be one side of a refund link, or nil when it
  # can. `as:` is :refund for the incoming side, :purchase for the outgoing.
  # The link dialog shows the same reasons on rows it can't offer.
  def refund_link_blocker(as:)
    return :missing_entry unless entry
    return :not_an_inflow if as == :refund && !entry.amount.negative?
    return :not_an_outflow if as == :purchase && !entry.amount.positive?
    return :transfer if transfer? || transfer.present?
    return :split_parent if entry.split_parent?
    return :pending if pending?
    return :excluded if entry.excluded?

    nil
  end

  # What confirmed refunds gave back, in this purchase's currency, each
  # converted at its own date. Nil when a refund's currency has no rate for
  # its date.
  # Read from the database rather than the association, which can hold an
  # unsaved link (the one being validated) or miss one made elsewhere.
  # `currency` lets an edit that changes the purchase's currency check against
  # the new one.
  def refunded_amount(excluding: nil, currency: entry.currency)
    refunds = Refund.confirmed.where(outflow_transaction_id: id).includes(inflow_transaction: :entry)
    refunds = refunds.where.not(id: excluding.id) if excluding&.persisted?

    refunds.to_a.sum(Money.new(0, currency)) do |refund|
      refund_entry = refund.refund_entry
      begin
        refund_entry.amount_money.abs.exchange_to(currency, date: refund_entry.date)
      rescue Money::ConversionError
        return nil
      end
    end
  end

  # True when confirmed refunds gave back more than the purchase cost, which
  # only exchange rates can cause. Reports still never count it below zero.
  def over_refunded?
    refunded = refunded_amount
    refunded.present? && refunded > entry.amount_money
  end

  # How much of this purchase is still open to refund. Nil when the refunded
  # total can't be converted.
  def refundable_remaining(excluding: nil)
    refunded = refunded_amount(excluding: excluding)
    return if refunded.nil?

    remaining = entry.amount_money - refunded
    remaining.negative? ? Money.new(0, entry.currency) : remaining
  end

  # What the purchase cost once its refunds came back, never below zero.
  def net_cost
    refundable_remaining
  end

  def copy_category_to_refunds
    refunds_as_outflow.confirmed.includes(:inflow_transaction).find_each(&:copy_purchase_category)
  end

  # A linked transaction's list row shows the other side (a purchase its net
  # cost, both a tooltip naming the other side), so a change to either must
  # refresh the other's cached row too.
  def touch_refund_counterparts
    links = [ refund_as_inflow, *refunds_as_outflow ].compact.select { |link| link.persisted? && !link.destroyed? }
    ids = links.map { |link| link.inflow_transaction_id == id ? link.outflow_transaction_id : link.inflow_transaction_id }
    Entry.where(entryable_type: "Transaction", entryable_id: ids).touch_all if ids.any?
  end

  # Drops every refund link on this transaction and records why, for
  # support. Used when a sync or edit leaves a link without meaning (a sign
  # flip, the transaction becoming a transfer). Amount and date changes that
  # keep both sides valid keep the link.
  def release_refund_links!(reason:)
    links = [ refund_as_inflow, *refunds_as_outflow ].compact
    return if links.empty?

    links.each do |link|
      link.destroy!
      DebugLogEntry.capture(
        category: "refunds",
        level: "warn",
        message: "Refund link removed: #{reason.to_s.humanize(capitalize: false)}",
        source: self.class.name,
        account: entry&.account,
        metadata: {
          refund_id: link.id,
          refund_transaction_id: link.inflow_transaction_id,
          purchase_transaction_id: link.outflow_transaction_id,
          reason: reason
        }
      )
    end

    association(:refund_as_inflow).reset
    association(:refunds_as_outflow).reset
  end

  # Called after this transaction's entry amount changed. A refund that is
  # no longer incoming, or a purchase that is no longer outgoing, can't stay
  # linked.
  def release_refund_links_after_sign_change!
    if refund_as_inflow && !entry.amount.negative?
      release_refund_links!(reason: "sign_changed")
    elsif refunds_as_outflow.any? && !entry.amount.positive?
      release_refund_links!(reason: "sign_changed")
    end
  end
end
