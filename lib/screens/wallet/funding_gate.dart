import 'package:danawallet/generated/rust/api/structs/amount.dart';

/// Whether the home screen shows the fund-your-wallet placeholder instead of
/// the main wallet screen.
///
/// The placeholder is for the empty wallet: zero balance and no transaction
/// history. [amount] is the displayed balance (confirmed + unconfirmed
/// change); [pendingBalanceSat] is the frigate unconfirmed balance (B4.1) —
/// null when there are no pending candidates.
bool showsFundingScreen(
    Amount amount, bool hasTransactionHistory, int? pendingBalanceSat) {
  if (amount.field0 != BigInt.zero) return false;
  if (hasTransactionHistory) return false;
  // F-fundscreen: a pending (unconfirmed-only) push is wallet activity —
  // the main screen renders it through the B4.1 unconfirmed balance line,
  // so the placeholder must not hold an otherwise-empty wallet. A null
  // pending means no candidates; a 0-sat sum is not activity either (it
  // must never render as "+0 unconfirmed").
  if (pendingBalanceSat != null && pendingBalanceSat > 0) return false;
  return true;
}
