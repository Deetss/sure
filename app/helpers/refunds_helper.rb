module RefundsHelper
  # Whether the drawer offers to link this transaction to a purchase: money
  # coming in, not linked yet, nothing that rules a link out, and a user with
  # Preview features who can edit its account. Used by the drawer and the
  # category picker.
  def offer_refund_link?(entry)
    return false unless entry.transaction? && preview_features_enabled?
    return false unless AccountPolicy.new(Current.user, entry.account).permits?(:write)

    transaction = entry.transaction
    transaction.refund_as_inflow.nil? && transaction.refund_link_blocker(as: :refund).nil?
  end

  # Title of the drawer's refund section, or nil when the transaction has no
  # confirmed refund link on either side.
  def refund_section_title(entry)
    if confirmed_refund_link(entry)
      t("transactions.refund.refund_title")
    elsif confirmed_purchase_refunds(entry).any?
      t("transactions.refund.purchase_title")
    end
  end

  # The confirmed link that makes this transaction a refund, or nil.
  def confirmed_refund_link(entry)
    return unless entry.transaction?

    link = entry.transaction.refund_as_inflow
    link if link&.confirmed?
  end

  # A purchase's confirmed refunds, oldest first, with their entries.
  def confirmed_purchase_refunds(entry)
    return [] unless entry.transaction?

    entry.transaction.refunds_as_outflow.confirmed
      .includes(inflow_transaction: { entry: :account })
      .sort_by { |link| [ link.refund_entry.date, link.created_at ] }
  end

  # What excluding does to a refund link, under the drawer's exclude toggle.
  def refund_exclude_note(entry)
    return unless entry.transaction?

    if entry.transaction.refund?
      t("transactions.refund.exclude_refund_note")
    elsif entry.transaction.refunded?
      t("transactions.refund.exclude_purchase_note")
    end
  end

  # The drawer's delete confirmation, which says when a refund link goes too.
  def delete_transaction_confirm(entry)
    return CustomConfirm.for_noun_deletion("transaction") unless entry.transaction? && entry.transaction.refund_linked?

    CustomConfirm.new(
      title: t("shared.custom_confirm.resource_deletion_title", resource: "Transaction"),
      body: t("transactions.refund.delete_body"),
      btn_text: t("shared.custom_confirm.resource_deletion_btn_text", resource: "Transaction"),
      destructive: true
    )
  end

  # [:refund, [link]], [:refunded, links] or nil, for a list row: the row's
  # side of its confirmed refund links, and the links. Uses the links the
  # transactions list loads for its page, and asks the row itself elsewhere.
  def refund_row_links(transaction)
    if @refund_links_by_inflow
      inflow = @refund_links_by_inflow[transaction.id]
      return [ :refund, [ inflow ] ] if inflow

      outflows = @refund_links_by_outflow[transaction.id]
      [ :refunded, outflows ] if outflows.present?
    elsif transaction.refund?
      [ :refund, [ transaction.refund_as_inflow ] ]
    elsif transaction.refunded?
      [ :refunded, transaction.refunds_as_outflow.select(&:confirmed?) ]
    end
  end

  # What a list row shows for its refund links, or nil:
  #   state      :refund or :refunded
  #   text       the label under the amount
  #   net_cost   a refunded purchase's net cost (nil when a missing rate
  #              leaves it unknown)
  #   amount     what the row shows in place of its own amount, which is then
  #              struck through by the label: a purchase's net cost, or zero
  #              for a refund, which counts only through its purchase
  #   heading    the hover card's title
  #   entries    the other side's entries, for the hover card, oldest first
  def refund_row_label(transaction)
    state, links = refund_row_links(transaction)
    return unless state

    if state == :refund
      { state:, text: t("transactions.transaction.refund"), net_cost: nil,
        amount: Money.new(0, transaction.entry.currency),
        heading: t("transactions.transaction.refund_tooltip"), entries: [ links.first.purchase_entry ] }
    else
      net_cost = transaction.net_cost
      refunds = links.sort_by { |link| [ link.refund_entry.date, link.created_at ] }
      { state:, text: refunded_label_for(net_cost), net_cost:,
        amount: (-net_cost if net_cost),
        heading: t("transactions.transaction.refunded_tooltip"), entries: refunds.map(&:refund_entry) }
    end
  end

  # The amount a list row shows, signed as the list shows it: a refunded
  # purchase's net cost, zero for a linked refund, otherwise the entry's own.
  def entry_list_amount(entry)
    (refund_row_label(entry.entryable)&.dig(:amount) if entry.transaction?) || -entry.amount_money
  end

  # Turbo Stream replacements for the category cells of a purchase's linked
  # refunds, which show the purchase's category (Transaction#copy_category_to_refunds).
  # A refund row that isn't on the page is simply not found, so the streams
  # are harmless there.
  def refund_category_streams(purchase)
    refunds = Transaction.where(id: purchase.refunds_as_outflow.confirmed.select(:inflow_transaction_id))
      .includes(refund_as_inflow: { outflow_transaction: :category })
    refunds.flat_map do |refund|
      %w[mobile desktop].map do |variant|
        turbo_stream.replace(dom_id(refund, "category_menu_#{variant}"),
                             partial: "transactions/transaction_category",
                             locals: { transaction: refund, variant: variant })
      end + [
        turbo_stream.replace("category_name_mobile_#{refund.id}",
                             partial: "categories/category_name_mobile", locals: { transaction: refund })
      ]
    end
  end

  # The purchase's label in the link dialog's confirm step: what it would read
  # once linked. Nil when a missing rate leaves the net cost unknown.
  def refund_preview_label(summary)
    return unless summary

    refunded_label_for(summary.net_cost)
  end

  private
    def refunded_label_for(net_cost)
      if net_cost.nil?
        t("transactions.transaction.refunded")
      elsif net_cost.zero?
        t("transactions.transaction.fully_refunded")
      else
        t("transactions.transaction.partly_refunded")
      end
    end
end
