import '../l10n/app_localizations.dart';

/// Localized display name for an account type as returned by the API
/// (`depository`, `credit_card`, ...). Unknown types fall back to the raw
/// value.
String localizedAccountType(AppLocalizations l, String accountType) {
  switch (accountType) {
    case 'depository':
      return l.accountTypeDepository;
    case 'credit_card':
      return l.accountTypeCreditCard;
    case 'investment':
      return l.accountTypeInvestment;
    case 'loan':
      return l.accountTypeLoan;
    case 'property':
      return l.accountTypeProperty;
    case 'vehicle':
      return l.accountTypeVehicle;
    case 'crypto':
      return l.accountTypeCrypto;
    case 'other_asset':
      return l.accountTypeOtherAsset;
    case 'other_liability':
      return l.accountTypeOtherLiability;
    default:
      return accountType;
  }
}
