# Refunds

A [Refund](../../app/models/refund.rb) links an incoming transaction (the
refund, `inflow_transaction`) to the earlier purchase it gives money back for
(`outflow_transaction`). It sits beside [Transfer](../../app/models/transfer.rb)
and follows the same shape: a join row between two transactions, a `pending` or
`confirmed` status, and a [RejectedRefund](../../app/models/rejected_refund.rb)
for suggestions the user turned down. The transaction side lives in
[Transaction::Refundable](../../app/models/transaction/refundable.rb).

## Rules

- A refund always has a purchase. There is no refund kind and no unlinked
  refund: an incoming transaction without a link is ordinary income.
- One refund links to one purchase; a purchase can have many refunds. A credit
  that covers several purchases is split first, and each part is linked.
- Both sides belong to the same family; they may be in different accounts and
  currencies.
- The refund is money coming in (negative entry amount) and the purchase money
  going out (positive). Neither may be a transfer leg, a split parent, pending
  or excluded. A split part can be linked on either side.
  `Transaction#refund_link_blocker` returns the reason a transaction can't be
  linked, for both validation and the link dialog.
- The refund is dated on or after its purchase.
- Confirmed refunds on a purchase add up to at most the purchase amount, each
  converted to the purchase's currency at the refund's date. The cap holds for
  a refund in the purchase's currency. A refund in another currency may go
  over, since the rate alone can tip a full refund past the purchase;
  `Transaction#over_refunded?` flags it so the UI can warn. When a rate is
  missing the link is allowed and `Refund#cap_unverified?` is set.
- `Refund.link!` and `#confirm!` lock both transactions first
  (`Refund.lock_legs`), so two links to one purchase can't both pass the cap
  and a split can't land between the check and the insert.
- A confirmed link copies the purchase's category to the refund unless the
  refund's category is locked: `Refund.link!` when it creates one, `#confirm!`
  when a suggestion is confirmed. Creating a pending suggestion copies nothing.

## When the rules run

The rules run when a link is created, moved or confirmed, not on every later
save. A bank sync that edits either side afterwards must never make the link,
or the entries, unsavable:

- Amount and date changes from a sync keep the link. The purchase's net cost
  is clamped at zero.
- A sign flip on either side, or either side becoming a transfer leg, removes
  the link and records a `DebugLogEntry` in the `refunds` category.
- User edits save with the `:user_edit` validation context: the transaction
  drawer, the API update and bulk update. It adds
  `Entry#refund_link_rules_still_hold`: a purchase can't drop below what was
  refunded or move after its first refund, and a refund can't move before its
  purchase or above what is left. Only the changed attribute is checked, the
  amount cap only within one currency, and a blank amount or date is left to
  the presence validations.
- Deleting either transaction deletes the link (`dependent: :destroy`, and
  `on_delete: :cascade` on both foreign keys); the other side stands alone.

## Accounting

A confirmed refund counts through its purchase. The purchase is reported at its
net cost: its amount less what its confirmed refunds gave back, each refund
converted to the family currency at its own date, never below zero. The
refund's own row is left out of every report. So the money is never income, and
it lowers spending in the purchase's month, category, tags and account; account
balances are untouched. A pending (suggested) refund changes nothing, and an
excluded or pending refund gives nothing back yet. An excluded purchase takes
its refunds out of reports with it.

- `IncomeStatement::ScopedTransactionsQuery` does this for every income
  statement query: `converted_amount_sql` nets the purchase and
  `confirmed_refund_excluded_sql` drops the refund row. `Totals`
  (through `reportable_conditions_sql`), `FamilyStats`, `CategoryStats` and
  `DailyExpenseTotals` all use them, so budgets, the dashboard, both Sankeys
  and insights follow. A new query over income or expenses must use both.
- The Reports page builds some breakdowns in Ruby. They use
  `Transaction.excluding_confirmed_refunds` and pass
  `Refund.refunded_totals` to `ReportsController#report_amount_converter`.

## Category

A confirmed refund carries its purchase's category, the way a transfer's
inflow leg shows its outflow's. `Refund#copy_purchase_category` copies it on
link, over a locked category and including none, and the purchase copies any
later change to its confirmed refunds (`Transaction::Refundable`). While
linked, `Transaction#category_set_on_refunded_purchase?` makes the category
read-only: `category_editable?` is false, the category endpoint and the
drawer's update refuse a new one, and the list and drawer show the
purchase's category greyed with a note. A linked refund is never
Uncategorized: `Refund::NOT_CONFIRMED_REFUND_SQL` or
`excluding_confirmed_refunds` sits next to `UNCATEGORIZED_EXCLUDED_KINDS`
in the Uncategorized filter, `Entry.uncategorized_transactions`, the Bayes
and AI categorizers and the category rule action. After an unlink the
refund keeps the copy and is editable again. When the purchase's category changes from the
category menu or the drawer, `RefundsHelper#refund_category_streams` also
replaces its refunds' category cells, so a refund on the same page updates
without a reload.

## Linking by hand

Linking is behind Preview features; unlinking is not, so a link stays
removable after the preview is turned off.

- `RefundsController` is nested under the refund's entry
  (`/transactions/:transaction_id/refund`): `new` searches or, with
  `purchase_id`, previews the link with `Refund#summary`; `create` calls
  `Refund.link!`; `destroy` removes the link. The user needs write access to
  both accounts.
- `Refund::PurchaseSearch` lists outflows on or before the refund's date in
  accounts the user can write to, through `Transaction::Search`. With no query,
  likely matches (same merchant, or the same name after
  `Transaction::LabelNormalizer`) come first. Purchases that can't take the
  refund are shown with the reason, not hidden.
- `RefundsHelper` holds the drawer and list logic: the link offer, the refund
  section on either side, the exclude note, the delete confirmation and the
  list row's label. `TransactionsController#index` loads the page's confirmed
  links with both sides, so the rows don't query one by one. A refunded
  purchase's row shows its net cost and a refund's row zero, each with its
  own amount struck through under the label (`RefundsHelper#entry_list_amount`,
  which the day totals sum too), and
  each row's tooltip names the other side. Saving a linked entry's name,
  amount, currency, date or excluded flag therefore touches the other side's
  entries (`Transaction#touch_refund_counterparts`) to refresh their cached
  rows.
- The category picker offers "Match refund to purchase" on the same terms as
  the drawer (`offer_refund_link?`).
- `TransactionsController#update` saves with the `:user_edit` context, and the
  drawer shows a rejected edit's errors.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, on create and again on confirm, so a
  pending transfer suggestion can't take over a leg linked since. It takes
  `FOR KEY SHARE` on both legs first, which conflicts with `Refund.lock_legs`,
  so a transfer and a refund link can't both pass their checks. Auto transfer matching skips refund-linked legs, and skips
  just the pair when a link lands mid-run. The "set as transfer" rule action
  leaves them alone without failing the run.
- `Transaction#splittable?` is false for either side of a link.
- Editing, unsplitting or deleting a split is refused while a part has a
  confirmed refund link (`Entry::SplitPartRefundLinkedError`, a
  `SplitPartTransferredError`), since replacing the part would delete the link
  unasked. A pending suggestion on a part goes with it.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.
