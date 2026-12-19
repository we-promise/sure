import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_fr.dart';
import 'app_localizations_sv.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
      : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
    delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
  ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('fr'),
    Locale('sv')
  ];

  /// Application title shown in the OS task switcher.
  ///
  /// In en, this message translates to:
  /// **'Sure Finances'**
  String get appTitle;

  /// Generic cancel action label.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get commonCancel;

  /// Generic save/confirm action label.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get commonSave;

  /// Generic retry action label.
  ///
  /// In en, this message translates to:
  /// **'Try Again'**
  String get commonTryAgain;

  /// Generic delete action label.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get commonDelete;

  /// Label for the 'All' filter chip (currency filter, category filter, etc.).
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get commonAll;

  /// Generic refresh action label.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get commonRefresh;

  /// Generic close/dismiss action label.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get commonClose;

  /// Generic undo action label.
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get commonUndo;

  /// Suggested chat prompt on the empty assistant screen.
  ///
  /// In en, this message translates to:
  /// **'What is my current net worth?'**
  String get chatSuggestionNetWorth;

  /// Suggested chat prompt on the empty assistant screen.
  ///
  /// In en, this message translates to:
  /// **'How has my spending changed this month?'**
  String get chatSuggestionSpending;

  /// Suggested chat prompt on the empty assistant screen.
  ///
  /// In en, this message translates to:
  /// **'How can I improve my savings rate?'**
  String get chatSuggestionSavings;

  /// Suggested chat prompt on the empty assistant screen.
  ///
  /// In en, this message translates to:
  /// **'What are my biggest expenses lately?'**
  String get chatSuggestionExpenses;

  /// Label for the email text field on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Email'**
  String get loginEmailLabel;

  /// Validation error when email field is empty.
  ///
  /// In en, this message translates to:
  /// **'Email is required'**
  String get loginEmailRequired;

  /// Validation error when email format is invalid.
  ///
  /// In en, this message translates to:
  /// **'Please enter a valid email'**
  String get loginEmailInvalid;

  /// Label for the password field on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get loginPasswordLabel;

  /// Validation error when password field is empty.
  ///
  /// In en, this message translates to:
  /// **'Password is required'**
  String get loginPasswordRequired;

  /// Primary sign-in button label.
  ///
  /// In en, this message translates to:
  /// **'Sign in'**
  String get loginSignIn;

  /// Google SSO button label.
  ///
  /// In en, this message translates to:
  /// **'Sign in with Google'**
  String get loginSignInWithGoogle;

  /// Label for the MFA code input field.
  ///
  /// In en, this message translates to:
  /// **'Authentication Code'**
  String get loginMfaLabel;

  /// Label for the API key input field.
  ///
  /// In en, this message translates to:
  /// **'API Key'**
  String get loginApiKeyLabel;

  /// Bottom navigation label for the Home (dashboard) tab.
  ///
  /// In en, this message translates to:
  /// **'Home'**
  String get navHome;

  /// Bottom navigation label for the Intro tab.
  ///
  /// In en, this message translates to:
  /// **'Intro'**
  String get navIntro;

  /// Bottom navigation label for the AI assistant tab.
  ///
  /// In en, this message translates to:
  /// **'Assistant'**
  String get navAssistant;

  /// Bottom navigation label for the More tab.
  ///
  /// In en, this message translates to:
  /// **'More'**
  String get navMore;

  /// Snackbar message when a sync attempt fails.
  ///
  /// In en, this message translates to:
  /// **'Sync failed'**
  String get dashboardSyncError;

  /// Snackbar message when a sync attempt fails with retry instruction.
  ///
  /// In en, this message translates to:
  /// **'Sync failed. Please try again.'**
  String get dashboardSyncFailed;

  /// Snackbar message while accounts are being refreshed after a transaction.
  ///
  /// In en, this message translates to:
  /// **'Refreshing accounts…'**
  String get dashboardRefreshing;

  /// Snackbar message shown after accounts refresh completes.
  ///
  /// In en, this message translates to:
  /// **'Accounts updated'**
  String get dashboardAccountsUpdated;

  /// Snackbar message while sync is in progress.
  ///
  /// In en, this message translates to:
  /// **'Syncing data from server…'**
  String get dashboardSyncing;

  /// Label shown in the sync status indicator after a successful sync.
  ///
  /// In en, this message translates to:
  /// **'Synced'**
  String get dashboardSynced;

  /// Error state message when accounts fail to load.
  ///
  /// In en, this message translates to:
  /// **'Failed to load accounts'**
  String get dashboardErrorLoadingAccounts;

  /// Empty state message when no accounts exist.
  ///
  /// In en, this message translates to:
  /// **'No accounts yet'**
  String get dashboardNoAccounts;

  /// Empty state subtitle when no accounts exist.
  ///
  /// In en, this message translates to:
  /// **'Add accounts in the web app to see them here.'**
  String get dashboardNoAccountsSubtitle;

  /// Empty state when the active account filter returns no results.
  ///
  /// In en, this message translates to:
  /// **'No accounts match the current filter'**
  String get dashboardFilterEmpty;

  /// Title for the chat list screen / app bar.
  ///
  /// In en, this message translates to:
  /// **'Chats'**
  String get chatListTitle;

  /// FAB tooltip for creating a new chat.
  ///
  /// In en, this message translates to:
  /// **'New chat'**
  String get chatListNewChat;

  /// Empty-state heading on the chat list screen.
  ///
  /// In en, this message translates to:
  /// **'No chats yet'**
  String get chatListEmpty;

  /// Empty-state subtitle on the chat list screen.
  ///
  /// In en, this message translates to:
  /// **'Start a conversation with your AI assistant'**
  String get chatListEmptySubtitle;

  /// Title for the delete-chat confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Delete Chat'**
  String get chatListDeleteTitle;

  /// Placeholder title for a new conversation before it is saved.
  ///
  /// In en, this message translates to:
  /// **'New Conversation'**
  String get chatConversationNewTitle;

  /// Hint text inside the chat message input field.
  ///
  /// In en, this message translates to:
  /// **'Ask anything about your finances…'**
  String get chatConversationMessageHint;

  /// Greeting shown in a new conversation when the user's first name is known.
  ///
  /// In en, this message translates to:
  /// **'Hi {firstName}, how can I help?'**
  String chatConversationGreetingWithName(String firstName);

  /// Greeting shown in a new conversation when the user's first name is not available.
  ///
  /// In en, this message translates to:
  /// **'Hi there, how can I help?'**
  String get chatConversationGreetingNoName;

  /// App bar title for the new-transaction form.
  ///
  /// In en, this message translates to:
  /// **'New Transaction'**
  String get transactionFormNewTitle;

  /// Label for the transaction type segmented control.
  ///
  /// In en, this message translates to:
  /// **'Type'**
  String get transactionFormTypeLabel;

  /// Segment label for an expense transaction.
  ///
  /// In en, this message translates to:
  /// **'Expense'**
  String get transactionFormTypeExpense;

  /// Segment label for an income transaction.
  ///
  /// In en, this message translates to:
  /// **'Income'**
  String get transactionFormTypeIncome;

  /// Label for the amount input field.
  ///
  /// In en, this message translates to:
  /// **'Amount'**
  String get transactionFormAmountLabel;

  /// Validation error when amount is empty.
  ///
  /// In en, this message translates to:
  /// **'Amount is required'**
  String get transactionFormAmountRequired;

  /// Validation error when amount is not a number.
  ///
  /// In en, this message translates to:
  /// **'Please enter a valid amount'**
  String get transactionFormAmountInvalid;

  /// Label for the date picker field.
  ///
  /// In en, this message translates to:
  /// **'Date'**
  String get transactionFormDateLabel;

  /// Label for the transaction name/payee field.
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get transactionFormNameLabel;

  /// Label for the category picker field.
  ///
  /// In en, this message translates to:
  /// **'Category'**
  String get transactionFormCategoryLabel;

  /// App bar title for the edit-transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Edit Transaction'**
  String get transactionEditTitle;

  /// Label for the name field in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get transactionEditNameLabel;

  /// Validation error when name is empty in edit form.
  ///
  /// In en, this message translates to:
  /// **'Name is required'**
  String get transactionEditNameRequired;

  /// Label for the notes field in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Notes'**
  String get transactionEditNotesLabel;

  /// Label for the category field in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Category'**
  String get transactionEditCategoryLabel;

  /// Label for the merchant field in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Merchant'**
  String get transactionEditMerchantLabel;

  /// Label for the tags field in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Tags'**
  String get transactionEditTagsLabel;

  /// In-progress label shown on the save button while saving.
  ///
  /// In en, this message translates to:
  /// **'Saving…'**
  String get transactionEditSaving;

  /// Title for the single-transaction delete confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Delete Transaction'**
  String get transactionsListDeleteTitle;

  /// Body of the delete confirmation dialog for a named transaction.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete \"{name}\"?'**
  String transactionsListDeleteSingleContent(String name);

  /// Title for the multi-transaction delete confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Delete Transactions'**
  String get transactionsListDeleteMultiTitle;

  /// Body of the multi-transaction delete confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete the selected transactions?'**
  String get transactionsListDeleteMultiContent;

  /// Empty-state message when no transactions exist.
  ///
  /// In en, this message translates to:
  /// **'No transactions'**
  String get transactionsListEmpty;

  /// Snackbar message when the API returns an auth failure.
  ///
  /// In en, this message translates to:
  /// **'Authentication failed: Please log in again'**
  String get transactionsListAuthFailed;

  /// Empty-state heading when an account has no transactions.
  ///
  /// In en, this message translates to:
  /// **'No transactions yet'**
  String get transactionsListNoTransactionsYet;

  /// Empty-state subtitle prompting the user to add their first transaction.
  ///
  /// In en, this message translates to:
  /// **'Tap + to add your first transaction'**
  String get transactionsListEmptyAddFirst;

  /// Empty state shown when category filter returns no transactions.
  ///
  /// In en, this message translates to:
  /// **'No transactions match this category'**
  String get transactionsListNoCategoryMatch;

  /// Button label on the transactions error state.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get transactionsListRetry;

  /// Snackbar after a single transaction is deleted.
  ///
  /// In en, this message translates to:
  /// **'Transaction deleted'**
  String get transactionsListDeletedSuccess;

  /// Snackbar when deleting a single transaction fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete transaction'**
  String get transactionsListSingleDeleteFailed;

  /// Snackbar message after multiple transactions are deleted.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, one{Deleted {count} transaction} other{Deleted {count} transactions}}'**
  String transactionsListDeletedMulti(int count);

  /// Snackbar when multi-delete fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete transactions'**
  String get transactionsListDeleteFailed;

  /// Snackbar when delete fails due to missing token.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete: No access token'**
  String get transactionsListDeleteNoToken;

  /// Title for the undo-transaction dialog.
  ///
  /// In en, this message translates to:
  /// **'Undo Transaction'**
  String get transactionsListUndoTitle;

  /// Confirmation question for removing a pending transaction.
  ///
  /// In en, this message translates to:
  /// **'Remove this pending transaction?'**
  String get transactionsListUndoRemovePending;

  /// Confirmation question for restoring a transaction.
  ///
  /// In en, this message translates to:
  /// **'Restore this transaction?'**
  String get transactionsListUndoRestoreConfirm;

  /// Snackbar after a pending transaction is removed.
  ///
  /// In en, this message translates to:
  /// **'Pending transaction removed'**
  String get transactionsListUndoPendingRemoved;

  /// Snackbar after a transaction is restored.
  ///
  /// In en, this message translates to:
  /// **'Transaction restored'**
  String get transactionsListUndoRestored;

  /// Snackbar when undoing a transaction fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to undo transaction'**
  String get transactionsListUndoFailed;

  /// Settings section header for display/appearance options.
  ///
  /// In en, this message translates to:
  /// **'Display'**
  String get settingsSectionDisplay;

  /// Settings section header for server/connection options.
  ///
  /// In en, this message translates to:
  /// **'Connection'**
  String get settingsSectionConnection;

  /// Settings section header for data import/export options.
  ///
  /// In en, this message translates to:
  /// **'Data Management'**
  String get settingsSectionDataManagement;

  /// Settings section header for security options.
  ///
  /// In en, this message translates to:
  /// **'Security'**
  String get settingsSectionSecurity;

  /// Settings section header for destructive actions.
  ///
  /// In en, this message translates to:
  /// **'Danger Zone'**
  String get settingsSectionDangerZone;

  /// Label for the theme picker setting.
  ///
  /// In en, this message translates to:
  /// **'Theme'**
  String get settingsThemeLabel;

  /// Theme option: follow system setting.
  ///
  /// In en, this message translates to:
  /// **'System'**
  String get settingsThemeSystem;

  /// Theme option: light mode.
  ///
  /// In en, this message translates to:
  /// **'Light'**
  String get settingsThemeLight;

  /// Theme option: dark mode.
  ///
  /// In en, this message translates to:
  /// **'Dark'**
  String get settingsThemeDark;

  /// Label for the custom proxy headers setting.
  ///
  /// In en, this message translates to:
  /// **'Custom Proxy Headers'**
  String get settingsProxyHeadersLabel;

  /// Label for the toggle that masks monetary amounts across the app.
  ///
  /// In en, this message translates to:
  /// **'Hide amounts'**
  String get settingsPrivacyHideAmountsLabel;

  /// Subtitle describing the hide-amounts toggle.
  ///
  /// In en, this message translates to:
  /// **'Mask money values across the app'**
  String get settingsPrivacyHideAmountsContent;

  /// Label for the biometric lock toggle.
  ///
  /// In en, this message translates to:
  /// **'Biometric Lock'**
  String get settingsBiometricLabel;

  /// Title of the dialog to enable biometric lock.
  ///
  /// In en, this message translates to:
  /// **'Enable biometric lock?'**
  String get settingsBiometricEnable;

  /// Body text of the enable-biometric dialog.
  ///
  /// In en, this message translates to:
  /// **'Require biometric authentication when resuming the app.'**
  String get settingsBiometricEnableContent;

  /// Label for the check-for-updates action.
  ///
  /// In en, this message translates to:
  /// **'Check for Updates'**
  String get settingsCheckForUpdates;

  /// Title for the update-available dialog.
  ///
  /// In en, this message translates to:
  /// **'Update Available'**
  String get settingsUpdateAvailableTitle;

  /// Body text for the update-available dialog.
  ///
  /// In en, this message translates to:
  /// **'Version {version} is available. Update now?'**
  String settingsUpdateAvailableContent(String version);

  /// Fallback used in the update-available dialog when the store version number is unknown (e.g. 'Version a newer version is available').
  ///
  /// In en, this message translates to:
  /// **'a newer version'**
  String get settingsUpdateNewerVersionFallback;

  /// Confirm button in the update-available dialog.
  ///
  /// In en, this message translates to:
  /// **'Update Now'**
  String get settingsUpdateNow;

  /// Snackbar when no update is available.
  ///
  /// In en, this message translates to:
  /// **'You\'re on the latest version.'**
  String get settingsNoUpdateAvailable;

  /// Snackbar when the update check fails.
  ///
  /// In en, this message translates to:
  /// **'Could not check for updates.'**
  String get settingsUpdateError;

  /// Title for the clear-all-data confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Clear All Data'**
  String get settingsClearDataTitle;

  /// Body text for the clear-all-data dialog.
  ///
  /// In en, this message translates to:
  /// **'This will remove all locally cached data. Your data on the server will not be affected.'**
  String get settingsClearDataContent;

  /// Confirm button in the clear-data dialog.
  ///
  /// In en, this message translates to:
  /// **'Clear Data'**
  String get settingsClearData;

  /// Snackbar after local data is cleared.
  ///
  /// In en, this message translates to:
  /// **'Local data cleared'**
  String get settingsClearDataSuccess;

  /// Title for the delete-account confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Delete Account'**
  String get settingsDeleteAccountTitle;

  /// Confirm button in the delete-account dialog.
  ///
  /// In en, this message translates to:
  /// **'Delete Account'**
  String get settingsDeleteAccount;

  /// Title for the sign-out confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Sign Out'**
  String get settingsSignOutTitle;

  /// Body text for the sign-out dialog.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to sign out?'**
  String get settingsSignOutContent;

  /// Confirm button in the sign-out dialog and settings list tile label.
  ///
  /// In en, this message translates to:
  /// **'Sign Out'**
  String get settingsSignOut;

  /// Label for the debug logs navigation tile.
  ///
  /// In en, this message translates to:
  /// **'Debug Logs'**
  String get settingsDebugLogs;

  /// App bar title for the SSO onboarding screen.
  ///
  /// In en, this message translates to:
  /// **'Link Your Account'**
  String get ssoOnboardingTitle;

  /// Tab label for linking an existing Sure account via SSO.
  ///
  /// In en, this message translates to:
  /// **'Link existing'**
  String get ssoOnboardingTabLink;

  /// Tab label for creating a new Sure account via SSO.
  ///
  /// In en, this message translates to:
  /// **'Create new'**
  String get ssoOnboardingTabCreate;

  /// Label for the first-name field on the SSO onboarding screen.
  ///
  /// In en, this message translates to:
  /// **'First Name'**
  String get ssoOnboardingFirstNameLabel;

  /// Label for the last-name field on the SSO onboarding screen.
  ///
  /// In en, this message translates to:
  /// **'Last Name'**
  String get ssoOnboardingLastNameLabel;

  /// Button label to link an existing account.
  ///
  /// In en, this message translates to:
  /// **'Link Account'**
  String get ssoOnboardingLinkButton;

  /// Button label to create a new account.
  ///
  /// In en, this message translates to:
  /// **'Create Account'**
  String get ssoOnboardingCreateButton;

  /// Tab and submit button label when the user has a pending household invitation to accept.
  ///
  /// In en, this message translates to:
  /// **'Accept Invitation'**
  String get ssoOnboardingAcceptInvitation;

  /// App bar title for the account calendar screen.
  ///
  /// In en, this message translates to:
  /// **'Account Calendar'**
  String get calendarTitle;

  /// Section header for the account-type selector on the calendar screen.
  ///
  /// In en, this message translates to:
  /// **'Account Type'**
  String get calendarAccountTypeSection;

  /// Segment label for asset-type accounts on the calendar.
  ///
  /// In en, this message translates to:
  /// **'Assets'**
  String get calendarSegmentAssets;

  /// Segment label for liability-type accounts on the calendar.
  ///
  /// In en, this message translates to:
  /// **'Liabilities'**
  String get calendarSegmentLiabilities;

  /// Placeholder shown in the account dropdown when none is selected.
  ///
  /// In en, this message translates to:
  /// **'Select Account'**
  String get calendarSelectAccount;

  /// Label for the monthly-change metric on the calendar screen.
  ///
  /// In en, this message translates to:
  /// **'Monthly Change'**
  String get calendarMonthlyChange;

  /// Empty-state message when no transactions exist for the selected day.
  ///
  /// In en, this message translates to:
  /// **'No transactions on this day'**
  String get calendarNoTransactions;

  /// Menu item title for Account Calendar in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Account Calendar'**
  String get moreCalendar;

  /// Subtitle for the Account Calendar menu item in the More screen.
  ///
  /// In en, this message translates to:
  /// **'View monthly balance changes by account'**
  String get moreCalendarSubtitle;

  /// Menu item title for Recent Transactions in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Recent Transactions'**
  String get moreRecentTransactions;

  /// Subtitle for the Recent Transactions menu item.
  ///
  /// In en, this message translates to:
  /// **'View recent transactions across all accounts'**
  String get moreRecentTransactionsSubtitle;

  /// Heading shown on the biometric lock screen.
  ///
  /// In en, this message translates to:
  /// **'App Locked'**
  String get biometricTitle;

  /// Subtitle shown on the biometric lock screen.
  ///
  /// In en, this message translates to:
  /// **'Authenticate to continue'**
  String get biometricSubtitle;

  /// Button label when biometric prompt is ready.
  ///
  /// In en, this message translates to:
  /// **'Unlock'**
  String get biometricUnlock;

  /// Button label while the biometric prompt is in progress.
  ///
  /// In en, this message translates to:
  /// **'Authenticating…'**
  String get biometricAuthenticating;

  /// Button to log out from the biometric lock screen.
  ///
  /// In en, this message translates to:
  /// **'Log out'**
  String get biometricLogOut;

  /// Headline on the backend configuration screen.
  ///
  /// In en, this message translates to:
  /// **'Configuration'**
  String get backendConfigTitle;

  /// Subtitle below the headline on the backend configuration screen.
  ///
  /// In en, this message translates to:
  /// **'Update your Sure server URL'**
  String get backendConfigSubtitle;

  /// Label for the example URLs info box on the config screen.
  ///
  /// In en, this message translates to:
  /// **'Example URLs'**
  String get backendConfigExampleUrlsLabel;

  /// Label for the server URL field on the config screen.
  ///
  /// In en, this message translates to:
  /// **'Sure server URL'**
  String get backendConfigUrlLabel;

  /// Hint text for the server URL field.
  ///
  /// In en, this message translates to:
  /// **'https://app.sure.am'**
  String get backendConfigUrlHint;

  /// Label for the custom proxy headers section on the config screen.
  ///
  /// In en, this message translates to:
  /// **'Custom proxy headers'**
  String get backendConfigProxyHeadersLabel;

  /// Subtitle for the proxy headers expansion tile when no headers are configured.
  ///
  /// In en, this message translates to:
  /// **'Optional headers for a reverse proxy or auth gateway'**
  String get backendConfigProxyHeadersSubtitle;

  /// Subtitle for the proxy headers expansion tile when headers are configured.
  ///
  /// In en, this message translates to:
  /// **'{count} configured'**
  String backendConfigProxyHeadersCount(int count);

  /// Label on the test-connection button while the test is in progress.
  ///
  /// In en, this message translates to:
  /// **'Testing…'**
  String get backendConfigTesting;

  /// Button label to test the server connection.
  ///
  /// In en, this message translates to:
  /// **'Test Connection'**
  String get backendConfigTestButton;

  /// Button label to proceed after saving configuration.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get backendConfigContinueButton;

  /// Helper text below the config form.
  ///
  /// In en, this message translates to:
  /// **'You can change this later in the settings.'**
  String get backendConfigChangeHint;

  /// App bar title for the recent transactions screen.
  ///
  /// In en, this message translates to:
  /// **'Recent Transactions'**
  String get recentTransactionsTitle;

  /// Empty-state message on the recent transactions screen.
  ///
  /// In en, this message translates to:
  /// **'No Transactions'**
  String get recentTransactionsEmpty;

  /// Tooltip for the display-limit popup menu on the recent transactions screen.
  ///
  /// In en, this message translates to:
  /// **'Display Limit'**
  String get recentTransactionsDisplayLimit;

  /// Menu item label to show N recent transactions.
  ///
  /// In en, this message translates to:
  /// **'Show {count}'**
  String recentTransactionsShowN(int count);

  /// Empty-state subtitle prompting the user to pull to refresh.
  ///
  /// In en, this message translates to:
  /// **'Pull to refresh'**
  String get recentTransactionsPullToRefresh;

  /// App bar title for the log viewer screen.
  ///
  /// In en, this message translates to:
  /// **'Debug Logs'**
  String get logViewerTitle;

  /// Log level filter chip: show all log entries.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get logViewerFilterAll;

  /// Log level filter chip: show info entries only.
  ///
  /// In en, this message translates to:
  /// **'Info'**
  String get logViewerFilterInfo;

  /// Log level filter chip: show warning entries only.
  ///
  /// In en, this message translates to:
  /// **'Warning'**
  String get logViewerFilterWarning;

  /// Log level filter chip: show error entries only.
  ///
  /// In en, this message translates to:
  /// **'Error'**
  String get logViewerFilterError;

  /// Log level filter chip: show debug entries only.
  ///
  /// In en, this message translates to:
  /// **'Debug'**
  String get logViewerFilterDebug;

  /// Tooltip for the auto-scroll toggle button when auto-scroll is off.
  ///
  /// In en, this message translates to:
  /// **'Enable auto-scroll'**
  String get logViewerAutoScrollEnable;

  /// Tooltip for the auto-scroll toggle button when auto-scroll is on.
  ///
  /// In en, this message translates to:
  /// **'Disable auto-scroll'**
  String get logViewerAutoScrollDisable;

  /// Tooltip for the copy-logs action button.
  ///
  /// In en, this message translates to:
  /// **'Copy logs'**
  String get logViewerCopyLogs;

  /// Tooltip for the clear-logs action button.
  ///
  /// In en, this message translates to:
  /// **'Clear logs'**
  String get logViewerClearLogs;

  /// Snackbar message after logs are copied to the clipboard.
  ///
  /// In en, this message translates to:
  /// **'Logs copied to clipboard'**
  String get logViewerLogsCopied;

  /// Empty-state message shown when there are no log entries to display.
  ///
  /// In en, this message translates to:
  /// **'No logs yet'**
  String get logViewerEmpty;

  /// Message shown in the connectivity banner when the device has no network.
  ///
  /// In en, this message translates to:
  /// **'You are offline'**
  String get connectivityOffline;

  /// Connectivity banner message showing how many transactions are queued for sync.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, one{{count} transaction pending sync} other{{count} transactions pending sync}}'**
  String connectivityPendingSync(int count);

  /// Button label in the connectivity banner to trigger an immediate sync.
  ///
  /// In en, this message translates to:
  /// **'Sync Now'**
  String get connectivitySyncNow;

  /// Button label to add a new custom proxy header.
  ///
  /// In en, this message translates to:
  /// **'Add header'**
  String get proxyHeadersAddHeader;

  /// Label for the header-name input field.
  ///
  /// In en, this message translates to:
  /// **'Header name'**
  String get proxyHeadersNameLabel;

  /// Hint text for the header-name input (example header name).
  ///
  /// In en, this message translates to:
  /// **'X-Auth-Token'**
  String get proxyHeadersNameHint;

  /// Label for the header-value input field.
  ///
  /// In en, this message translates to:
  /// **'Header value'**
  String get proxyHeadersValueLabel;

  /// Tooltip for the remove-header icon button.
  ///
  /// In en, this message translates to:
  /// **'Remove header'**
  String get proxyHeadersRemove;

  /// Tooltip for the refresh button on the account detail header.
  ///
  /// In en, this message translates to:
  /// **'Refresh account details'**
  String get accountDetailRefreshTooltip;

  /// Section heading for the balance history chart in the account detail header.
  ///
  /// In en, this message translates to:
  /// **'Recent balance history'**
  String get accountDetailRecentBalanceHistory;

  /// Section heading for the top holdings list in the account detail header.
  ///
  /// In en, this message translates to:
  /// **'Top holdings'**
  String get accountDetailTopHoldings;

  /// Fallback label when a holding has no name.
  ///
  /// In en, this message translates to:
  /// **'Holding'**
  String get accountDetailHoldingFallback;

  /// Label for the cash position chip in the account detail header.
  ///
  /// In en, this message translates to:
  /// **'Cash {amount}'**
  String accountDetailCashChip(String amount);

  /// Snackbar shown on the biometric lock screen when authentication fails.
  ///
  /// In en, this message translates to:
  /// **'Authentication failed. Tap Unlock to try again.'**
  String get biometricLockFailedRetry;

  /// Reason shown in the system biometric prompt when enabling app lock from settings.
  ///
  /// In en, this message translates to:
  /// **'Verify biometric to enable app lock'**
  String get settingsBiometricVerifyReason;

  /// Snackbar shown when biometric verification fails while enabling app lock.
  ///
  /// In en, this message translates to:
  /// **'Biometric authentication failed.'**
  String get settingsBiometricFailed;

  /// Snackbar shown when the app store update link cannot be opened.
  ///
  /// In en, this message translates to:
  /// **'Unable to open store link'**
  String get settingsUpdateOpenStoreError;

  /// Snackbar shown when clearing local data fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to clear local data.'**
  String get settingsClearDataFailed;

  /// Snackbar shown after local data is cleared, prompting the user to pull to refresh.
  ///
  /// In en, this message translates to:
  /// **'Local data cleared successfully. Pull to refresh to sync from server.'**
  String get settingsClearDataSuccessDetailed;

  /// Snackbar shown when the contact/Discord link cannot be opened.
  ///
  /// In en, this message translates to:
  /// **'Unable to open link'**
  String get settingsContactOpenLinkError;

  /// Body text for the reset-account confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Resetting your account will delete all your accounts, categories, merchants, tags, and other data, but keep your user account intact.\n\nThis action cannot be undone. Are you sure?'**
  String get settingsResetAccountContent;

  /// Title and confirm button label for the reset-account action.
  ///
  /// In en, this message translates to:
  /// **'Reset Account'**
  String get settingsResetAccount;

  /// Snackbar shown after an account reset is initiated.
  ///
  /// In en, this message translates to:
  /// **'Account reset has been initiated. This may take a moment.'**
  String get settingsResetAccountInitiated;

  /// Snackbar shown when resetting the account fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to reset account'**
  String get settingsResetAccountFailed;

  /// Body text for the delete-account confirmation dialog on the settings screen.
  ///
  /// In en, this message translates to:
  /// **'Deleting your account will permanently remove all your data and cannot be undone.\n\nAre you sure you want to delete your account?'**
  String get settingsDeleteAccountConfirmContent;

  /// Snackbar shown when deleting the account fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete account'**
  String get settingsDeleteAccountFailed;

  /// Explanatory note shown in the custom proxy headers dialog.
  ///
  /// In en, this message translates to:
  /// **'Headers are sent by the app with API requests. External browser SSO pages may not receive them.'**
  String get settingsProxyHeadersNote;

  /// Snackbar shown after custom proxy headers are saved.
  ///
  /// In en, this message translates to:
  /// **'Custom proxy headers saved'**
  String get settingsProxyHeadersSaved;

  /// Snackbar shown when saving custom proxy headers fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to save custom proxy headers.'**
  String get settingsProxyHeadersSaveFailed;

  /// App version list tile title on the settings screen.
  ///
  /// In en, this message translates to:
  /// **'App Version: {version}'**
  String settingsAppVersion(String version);

  /// Subtitle for the check-for-updates list tile.
  ///
  /// In en, this message translates to:
  /// **'See if a newer version is available'**
  String get settingsCheckForUpdatesSubtitle;

  /// Title for the contact-us list tile on the settings screen.
  ///
  /// In en, this message translates to:
  /// **'Contact us'**
  String get settingsContactUs;

  /// Accessibility label for the debug logs list tile.
  ///
  /// In en, this message translates to:
  /// **'Open debug logs'**
  String get settingsDebugLogsSemantics;

  /// Subtitle for the debug logs list tile.
  ///
  /// In en, this message translates to:
  /// **'View app diagnostic logs'**
  String get settingsDebugLogsSubtitle;

  /// Title for the group-by-account-type toggle on the settings screen.
  ///
  /// In en, this message translates to:
  /// **'Group by Account Type'**
  String get settingsGroupByAccountType;

  /// Subtitle for the group-by-account-type toggle.
  ///
  /// In en, this message translates to:
  /// **'Group accounts by type (Crypto, Bank, etc.)'**
  String get settingsGroupByAccountTypeSubtitle;

  /// Title for the custom proxy headers list tile on the settings screen.
  ///
  /// In en, this message translates to:
  /// **'Custom proxy headers'**
  String get settingsProxyHeadersTileTitle;

  /// Subtitle for the custom proxy headers list tile when no headers are configured.
  ///
  /// In en, this message translates to:
  /// **'Optional headers for a reverse proxy or auth gateway'**
  String get settingsProxyHeadersTileSubtitleEmpty;

  /// Subtitle for the custom proxy headers list tile when headers are configured.
  ///
  /// In en, this message translates to:
  /// **'{count} configured'**
  String settingsProxyHeadersTileSubtitleCount(int count);

  /// Subtitle for the clear-local-data list tile.
  ///
  /// In en, this message translates to:
  /// **'Remove all cached transactions and accounts'**
  String get settingsClearDataTileSubtitle;

  /// Subtitle for the reset-account list tile in the danger zone.
  ///
  /// In en, this message translates to:
  /// **'Delete all accounts, categories, merchants, and tags but keep your user account'**
  String get settingsResetAccountTileSubtitle;

  /// Subtitle for the delete-account list tile in the danger zone.
  ///
  /// In en, this message translates to:
  /// **'Permanently remove all your data. This cannot be undone.'**
  String get settingsDeleteAccountTileSubtitle;

  /// Fallback display name when the user has no name set.
  ///
  /// In en, this message translates to:
  /// **'User'**
  String get settingsUserFallback;

  /// Body text for the multi-chat delete confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, one{Delete {count} chat? This cannot be undone.} other{Delete {count} chats? This cannot be undone.}}'**
  String chatListDeleteMultiContent(int count);

  /// Snackbar shown after multiple chats are deleted.
  ///
  /// In en, this message translates to:
  /// **'Chats deleted'**
  String get chatListDeletedSuccess;

  /// Snackbar shown when deleting multiple chats fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete chats'**
  String get chatListDeleteFailed;

  /// Banner on the chat list screen when some pages of chats failed to load.
  ///
  /// In en, this message translates to:
  /// **'Some chats may be missing. The list didn\'t finish loading.'**
  String get chatListIncomplete;

  /// Error-state heading on the chat list screen.
  ///
  /// In en, this message translates to:
  /// **'Failed to load chats'**
  String get chatListError;

  /// Relative time label for very recent chats.
  ///
  /// In en, this message translates to:
  /// **'Just now'**
  String get chatListJustNow;

  /// Body text for the single-chat delete confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete \"{title}\"?'**
  String chatListDeleteSingleContent(String title);

  /// Snackbar shown when the sign-up page cannot be opened.
  ///
  /// In en, this message translates to:
  /// **'Unable to open sign up page'**
  String get loginSignUpOpenError;

  /// Title for the API key login dialog on the login screen.
  ///
  /// In en, this message translates to:
  /// **'API Key Login'**
  String get loginApiKeyDialogTitle;

  /// Body text for the API key login dialog.
  ///
  /// In en, this message translates to:
  /// **'Enter your API key to sign in.'**
  String get loginApiKeyDialogBody;

  /// Fallback error shown when an API key login fails.
  ///
  /// In en, this message translates to:
  /// **'Invalid API key'**
  String get loginApiKeyInvalid;

  /// Sign-in button label in the API key login dialog.
  ///
  /// In en, this message translates to:
  /// **'Sign In'**
  String get loginApiKeySignIn;

  /// Leading text before the Sign Up link on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Demo account or '**
  String get loginDemoOrSignUpPrefix;

  /// Tappable Sign Up link text on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Sign Up'**
  String get loginSignUpLink;

  /// Trailing punctuation after the Sign Up link on the login screen.
  ///
  /// In en, this message translates to:
  /// **'!'**
  String get loginSignUpSuffix;

  /// Info banner shown when MFA is required during login.
  ///
  /// In en, this message translates to:
  /// **'Two-factor authentication is enabled. Enter your code.'**
  String get loginMfaInfo;

  /// Validation error when the MFA code field is empty.
  ///
  /// In en, this message translates to:
  /// **'Please enter your authentication code'**
  String get loginMfaCodeRequired;

  /// Divider label between primary and alternate sign-in options.
  ///
  /// In en, this message translates to:
  /// **'or'**
  String get loginOrDivider;

  /// Heading above the displayed server URL on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Sure server URL:'**
  String get loginServerUrlHeading;

  /// Button label to open the API key login dialog.
  ///
  /// In en, this message translates to:
  /// **'API-Key Login'**
  String get loginApiKeyLoginButton;

  /// Tooltip for the backend settings button on the login screen.
  ///
  /// In en, this message translates to:
  /// **'Backend Settings'**
  String get loginBackendSettingsTooltip;

  /// Snackbar shown when the session expires while editing a transaction.
  ///
  /// In en, this message translates to:
  /// **'Session expired. Please login again.'**
  String get transactionEditSessionExpired;

  /// Snackbar shown after a transaction is updated successfully.
  ///
  /// In en, this message translates to:
  /// **'Transaction updated'**
  String get transactionEditUpdated;

  /// Fallback snackbar shown when updating a transaction fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to update transaction'**
  String get transactionEditUpdateFailed;

  /// Validation error when the transaction name exceeds the maximum length.
  ///
  /// In en, this message translates to:
  /// **'Name must be {max} characters or fewer'**
  String transactionEditNameMaxLength(int max);

  /// Validation error when the transaction name contains control characters.
  ///
  /// In en, this message translates to:
  /// **'Name contains unsupported characters'**
  String get transactionEditNameInvalidChars;

  /// Validation error when the notes exceed the maximum length.
  ///
  /// In en, this message translates to:
  /// **'Notes must be {max} characters or fewer'**
  String transactionEditNotesMaxLength(int max);

  /// Validation error when the notes contain control characters.
  ///
  /// In en, this message translates to:
  /// **'Notes contain unsupported characters'**
  String get transactionEditNotesInvalidChars;

  /// Dropdown option representing no selected category in the edit form.
  ///
  /// In en, this message translates to:
  /// **'No category'**
  String get transactionEditNoCategory;

  /// Fallback dropdown label for the currently selected category when its name is unknown.
  ///
  /// In en, this message translates to:
  /// **'Current category'**
  String get transactionEditCurrentCategory;

  /// Dropdown option representing no selected merchant in the edit form.
  ///
  /// In en, this message translates to:
  /// **'No merchant'**
  String get transactionEditNoMerchant;

  /// Fallback dropdown label for the currently selected merchant when its name is unknown.
  ///
  /// In en, this message translates to:
  /// **'Current merchant'**
  String get transactionEditCurrentMerchant;

  /// Message shown when no tags are available to select in the edit form.
  ///
  /// In en, this message translates to:
  /// **'No tags available'**
  String get transactionEditNoTags;

  /// Fallback label for a selected tag whose name is unknown.
  ///
  /// In en, this message translates to:
  /// **'Unknown tag'**
  String get transactionEditUnknownTag;

  /// Notice shown when a transaction cannot be edited because it is not yet synced.
  ///
  /// In en, this message translates to:
  /// **'Only synced transactions can be edited from mobile.'**
  String get transactionEditSyncedOnly;

  /// Helper text under the category dropdown in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Choose a replacement category'**
  String get transactionEditCategoryHelper;

  /// Helper text under the merchant dropdown in the edit form.
  ///
  /// In en, this message translates to:
  /// **'Choose a replacement merchant'**
  String get transactionEditMerchantHelper;

  /// Snackbar shown when the session expires while creating a transaction.
  ///
  /// In en, this message translates to:
  /// **'Session expired. Please login again.'**
  String get transactionFormSessionExpired;

  /// Validation error when the amount field is empty in the create form.
  ///
  /// In en, this message translates to:
  /// **'Please enter an amount'**
  String get transactionFormAmountRequiredPrompt;

  /// Validation error when the amount is not a valid number.
  ///
  /// In en, this message translates to:
  /// **'Please enter a valid number'**
  String get transactionFormAmountInvalidNumber;

  /// Validation error when the amount is zero or negative.
  ///
  /// In en, this message translates to:
  /// **'Amount must be greater than 0'**
  String get transactionFormAmountTooSmall;

  /// Snackbar shown after a transaction is created while online.
  ///
  /// In en, this message translates to:
  /// **'Transaction created successfully'**
  String get transactionFormCreateSuccessOnline;

  /// Snackbar shown after a transaction is saved while offline.
  ///
  /// In en, this message translates to:
  /// **'Transaction saved (will sync when online)'**
  String get transactionFormCreateSuccessOffline;

  /// Snackbar shown when creating a transaction fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to create transaction'**
  String get transactionFormCreateFailed;

  /// Snackbar shown when an unexpected error occurs while creating a transaction.
  ///
  /// In en, this message translates to:
  /// **'Error: {error}'**
  String transactionFormGenericError(String error);

  /// Toggle label to hide the optional transaction fields.
  ///
  /// In en, this message translates to:
  /// **'Less'**
  String get transactionFormLess;

  /// Toggle label to show the optional transaction fields.
  ///
  /// In en, this message translates to:
  /// **'More'**
  String get transactionFormMore;

  /// Helper text for the date field in the create form.
  ///
  /// In en, this message translates to:
  /// **'Optional (default: today)'**
  String get transactionFormDateHelper;

  /// Helper text for the name field in the create form.
  ///
  /// In en, this message translates to:
  /// **'Optional (default: SureApp)'**
  String get transactionFormNameHelper;

  /// Placeholder shown while categories are loading in the create form.
  ///
  /// In en, this message translates to:
  /// **'Loading categories…'**
  String get transactionFormCategoryLoading;

  /// Helper text for the category dropdown in the create form.
  ///
  /// In en, this message translates to:
  /// **'Optional'**
  String get transactionFormCategoryHelper;

  /// Dropdown option representing no selected category in the create form.
  ///
  /// In en, this message translates to:
  /// **'No category'**
  String get transactionFormNoCategory;

  /// Submit button label on the create-transaction form.
  ///
  /// In en, this message translates to:
  /// **'Create Transaction'**
  String get transactionFormCreateButton;

  /// Helper text under the amount field indicating it is required.
  ///
  /// In en, this message translates to:
  /// **'Required'**
  String get transactionFormAmountHelper;

  /// Body text for the clear-logs confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to clear all logs?'**
  String get logViewerClearConfirm;

  /// Confirm button label in the clear-logs dialog.
  ///
  /// In en, this message translates to:
  /// **'Clear'**
  String get logViewerClear;

  /// Title for the edit-chat-title dialog.
  ///
  /// In en, this message translates to:
  /// **'Edit Title'**
  String get chatConversationEditTitle;

  /// Label for the chat title input field in the edit dialog.
  ///
  /// In en, this message translates to:
  /// **'Chat Title'**
  String get chatConversationTitleLabel;

  /// Tooltip for the refresh button in the chat conversation screen.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get chatConversationRefreshTooltip;

  /// Error-state heading when a chat fails to load.
  ///
  /// In en, this message translates to:
  /// **'Failed to load chat'**
  String get chatConversationLoadError;

  /// Title for the dialog prompting the user to enable AI chat.
  ///
  /// In en, this message translates to:
  /// **'Turn on AI Chat?'**
  String get navEnableAiChatTitle;

  /// Body text for the enable-AI-chat dialog.
  ///
  /// In en, this message translates to:
  /// **'AI Chat is currently disabled in your account settings. Would you like to turn it on now?'**
  String get navEnableAiChatContent;

  /// Dismiss button in the enable-AI-chat dialog.
  ///
  /// In en, this message translates to:
  /// **'Not now'**
  String get navEnableAiChatNotNow;

  /// Confirm button in the enable-AI-chat dialog.
  ///
  /// In en, this message translates to:
  /// **'Turn on AI'**
  String get navEnableAiChatConfirm;

  /// Snackbar shown when enabling AI chat fails.
  ///
  /// In en, this message translates to:
  /// **'Unable to enable AI right now.'**
  String get navEnableAiChatFailed;

  /// Tooltip for the edit button on a transaction row.
  ///
  /// In en, this message translates to:
  /// **'Edit transaction'**
  String get transactionsListEditTooltip;

  /// Snackbar shown when trying to sync without being signed in.
  ///
  /// In en, this message translates to:
  /// **'Please sign in to sync transactions'**
  String get connectivitySignInToSync;

  /// Snackbar shown after transactions sync successfully.
  ///
  /// In en, this message translates to:
  /// **'Transactions synced successfully'**
  String get connectivitySyncSuccess;

  /// Snackbar shown when a manual sync fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to sync transactions. Please try again.'**
  String get connectivitySyncFailed;

  /// Snackbar shown when authentication fails during a manual sync.
  ///
  /// In en, this message translates to:
  /// **'Unable to authenticate. Please try again.'**
  String get connectivityAuthFailed;

  /// Header text on the SSO onboarding screen showing the signed-in Google email.
  ///
  /// In en, this message translates to:
  /// **'Signed in as {email}'**
  String ssoOnboardingSignedInAs(String email);

  /// Header text on the SSO onboarding screen when the Google email is unknown.
  ///
  /// In en, this message translates to:
  /// **'Google account verified'**
  String get ssoOnboardingGoogleVerified;

  /// Explanatory note on the link-existing form prompting the user to enter their credentials.
  ///
  /// In en, this message translates to:
  /// **'Enter your existing account credentials to link with Google Sign-In.'**
  String get ssoOnboardingLinkCredentialsNote;

  /// Explanatory note on the create form when the user has a pending household invitation.
  ///
  /// In en, this message translates to:
  /// **'You have a pending invitation. Accept it to join an existing household.'**
  String get ssoOnboardingPendingInvitationNote;

  /// Explanatory note on the create form when creating a brand-new account via Google.
  ///
  /// In en, this message translates to:
  /// **'Create a new account using your Google identity.'**
  String get ssoOnboardingCreateIdentityNote;

  /// Validation error when the first-name field is empty on the SSO onboarding screen.
  ///
  /// In en, this message translates to:
  /// **'First name is required'**
  String get ssoOnboardingFirstNameRequired;

  /// Validation error when the last-name field is empty on the SSO onboarding screen.
  ///
  /// In en, this message translates to:
  /// **'Last name is required'**
  String get ssoOnboardingLastNameRequired;

  /// Error shown when the connection test times out.
  ///
  /// In en, this message translates to:
  /// **'Connection timeout. Please check the URL and try again.'**
  String get backendConfigTimeout;

  /// Message shown when the connection test succeeds.
  ///
  /// In en, this message translates to:
  /// **'Connection successful!'**
  String get backendConfigSuccess;

  /// Error shown when the server returns a non-success status during the connection test.
  ///
  /// In en, this message translates to:
  /// **'Server responded with status {code}. Please check if this is a Sure backend server.'**
  String backendConfigServerError(int code);

  /// Error shown when the connection test fails with an exception.
  ///
  /// In en, this message translates to:
  /// **'Connection failed: {error}'**
  String backendConfigConnectionFailed(String error);

  /// Error shown when saving the backend URL fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to save URL: {error}'**
  String backendConfigSaveFailed(String error);

  /// Validation error when the backend URL field is empty.
  ///
  /// In en, this message translates to:
  /// **'Please enter a backend URL'**
  String get backendConfigUrlRequired;

  /// Validation error when the backend URL is missing an http(s) scheme.
  ///
  /// In en, this message translates to:
  /// **'URL must start with http:// or https://'**
  String get backendConfigUrlScheme;

  /// Validation error when the backend URL is malformed.
  ///
  /// In en, this message translates to:
  /// **'Please enter a valid URL'**
  String get backendConfigUrlInvalid;

  /// Helper text below the custom proxy headers section on the backend config screen.
  ///
  /// In en, this message translates to:
  /// **'Headers are sent by the app with API requests. External browser SSO pages may not receive them.'**
  String get backendConfigHeadersHelp;

  /// Fallback label when a transaction's account cannot be resolved.
  ///
  /// In en, this message translates to:
  /// **'Unknown Account'**
  String get recentTransactionsUnknownAccount;

  /// Error message shown when account detail and balances both fail to load.
  ///
  /// In en, this message translates to:
  /// **'Account details are temporarily unavailable'**
  String get accountDetailUnavailable;

  /// Relative time label for a chat updated some minutes ago.
  ///
  /// In en, this message translates to:
  /// **'{minutes}m ago'**
  String chatListMinutesAgo(int minutes);

  /// Relative time label for a chat updated some hours ago.
  ///
  /// In en, this message translates to:
  /// **'{hours}h ago'**
  String chatListHoursAgo(int hours);

  /// Relative time label for a chat updated some days ago.
  ///
  /// In en, this message translates to:
  /// **'{days}d ago'**
  String chatListDaysAgo(int days);

  /// Fallback snackbar shown when creating a new conversation from the first message fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to start conversation. Please try again.'**
  String get chatConversationStartFailed;

  /// Menu item title for Budgets in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Budgets'**
  String get moreBudgets;

  /// Subtitle for the Budgets menu item in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Budgeted vs. actual spending by category'**
  String get moreBudgetsSubtitle;

  /// App bar title of the Budgets screen.
  ///
  /// In en, this message translates to:
  /// **'Budgets'**
  String get budgetsTitle;

  /// Tooltip for the button that shows the previous month's budget.
  ///
  /// In en, this message translates to:
  /// **'Previous month'**
  String get budgetsPreviousMonth;

  /// Tooltip for the button that shows the next month's budget.
  ///
  /// In en, this message translates to:
  /// **'Next month'**
  String get budgetsNextMonth;

  /// Label for the total amount budgeted for spending this month.
  ///
  /// In en, this message translates to:
  /// **'Budgeted'**
  String get budgetsBudgeted;

  /// Label for the amount actually spent this month.
  ///
  /// In en, this message translates to:
  /// **'Actual'**
  String get budgetsActual;

  /// Label for the amount left to spend this month.
  ///
  /// In en, this message translates to:
  /// **'Remaining'**
  String get budgetsRemaining;

  /// Label for the month's actual income in the budget summary.
  ///
  /// In en, this message translates to:
  /// **'Income'**
  String get budgetsIncome;

  /// Expected income for the month, shown next to actual income.
  ///
  /// In en, this message translates to:
  /// **'Expected {amount}'**
  String budgetsExpectedIncome(String amount);

  /// Budget limit shown after the amount spent in a category, e.g. '$120 of $300'.
  ///
  /// In en, this message translates to:
  /// **'of {amount}'**
  String budgetsOfAmount(String amount);

  /// Amount still available to spend in a category.
  ///
  /// In en, this message translates to:
  /// **'{amount} left'**
  String budgetsAmountLeft(String amount);

  /// Amount by which a category's spending exceeds its budget.
  ///
  /// In en, this message translates to:
  /// **'{amount} over'**
  String budgetsOverBy(String amount);

  /// Unspent amount carried over from the previous month into this category.
  ///
  /// In en, this message translates to:
  /// **'+{amount} rolled over'**
  String budgetsRolledOver(String amount);

  /// Shown for a subcategory without its own limit that draws from its parent category's budget.
  ///
  /// In en, this message translates to:
  /// **'Shared budget'**
  String get budgetsSharedBudget;

  /// Shown for a category with spending but no budgeted amount.
  ///
  /// In en, this message translates to:
  /// **'No budget'**
  String get budgetsNoLimit;

  /// Heading of the per-category budget list.
  ///
  /// In en, this message translates to:
  /// **'Categories'**
  String get budgetsCategoriesTitle;

  /// Filter showing only categories that are over budget, with how many there are.
  ///
  /// In en, this message translates to:
  /// **'Over budget ({count})'**
  String budgetsFilterOverBudget(int count);

  /// Badge on a category that has spent more than its budget.
  ///
  /// In en, this message translates to:
  /// **'Over budget'**
  String get budgetsOverBudget;

  /// Badge on a category that has spent at least 90% of its budget.
  ///
  /// In en, this message translates to:
  /// **'Near limit'**
  String get budgetsNearLimit;

  /// Label for one of several budgets that exist for the same month (household, personal or shared).
  ///
  /// In en, this message translates to:
  /// **'Budget {number}'**
  String budgetsBudgetNumber(int number);

  /// Title shown when the server has no budget for the selected month.
  ///
  /// In en, this message translates to:
  /// **'No budget for {month}'**
  String budgetsNoBudgetTitle(String month);

  /// Explains how to create a budget when none exists for the selected month.
  ///
  /// In en, this message translates to:
  /// **'Budgets are created in Sure on the web. Open Budgets there to set one up for this month.'**
  String get budgetsNoBudgetMessage;

  /// Shown when a budget exists for the month but has no amounts set.
  ///
  /// In en, this message translates to:
  /// **'No spending limits are set for this month yet. Set them up in Sure on the web.'**
  String get budgetsNotSetUpMessage;

  /// Shown when no category line has a budget or spending.
  ///
  /// In en, this message translates to:
  /// **'No budgeted categories or spending this month.'**
  String get budgetsNoCategories;

  /// Title shown when the budget cannot be loaded without a connection.
  ///
  /// In en, this message translates to:
  /// **'You\'re offline'**
  String get budgetsOfflineTitle;

  /// Shown when offline and the selected month has not been loaded yet.
  ///
  /// In en, this message translates to:
  /// **'Connect to the internet to load this month\'s budget.'**
  String get budgetsOfflineMessage;

  /// Banner shown when offline and the budget shown was loaded earlier in the session.
  ///
  /// In en, this message translates to:
  /// **'Offline. Showing the figures loaded earlier.'**
  String get budgetsOfflineCached;

  /// Banner shown when refreshing a budget fails but the month loaded earlier is still on screen.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t refresh. Showing the figures loaded earlier.'**
  String get budgetsRefreshFailed;

  /// Title shown when loading budgets fails.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load budgets'**
  String get budgetsLoadFailed;

  /// Shown when the budgets request is rejected as unauthorized.
  ///
  /// In en, this message translates to:
  /// **'Your session has expired. Please sign in again.'**
  String get budgetsSessionExpired;

  /// Empty state of a budget category's transaction list.
  ///
  /// In en, this message translates to:
  /// **'No transactions in this category for {month}.'**
  String budgetCategoryTransactionsEmpty(String month);

  /// Button that loads the next page of a budget category's transactions.
  ///
  /// In en, this message translates to:
  /// **'Load more'**
  String get budgetCategoryTransactionsLoadMore;

  /// Shown when a budget category's transactions fail to load.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load transactions'**
  String get budgetCategoryTransactionsLoadFailed;

  /// Menu item title for the Cash Flow report in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Cash Flow'**
  String get moreCashFlow;

  /// Subtitle for the Cash Flow menu item in the More screen.
  ///
  /// In en, this message translates to:
  /// **'Income, spending and savings by category'**
  String get moreCashFlowSubtitle;

  /// App bar title of the Cash Flow report screen.
  ///
  /// In en, this message translates to:
  /// **'Cash Flow'**
  String get cashFlowTitle;

  /// Period chip: the current month (web MTD), or the whole current custom month when the family has a custom month start day.
  ///
  /// In en, this message translates to:
  /// **'This month'**
  String get cashFlowPeriodCurrentMonth;

  /// Period chip: the previous month (web LM), following the family's custom month start day when set.
  ///
  /// In en, this message translates to:
  /// **'Last month'**
  String get cashFlowPeriodLastMonth;

  /// Period chip: last 30 days (web 30D).
  ///
  /// In en, this message translates to:
  /// **'Last 30 days'**
  String get cashFlowPeriodLast30Days;

  /// Period chip: last 90 days (web 90D).
  ///
  /// In en, this message translates to:
  /// **'Last 90 days'**
  String get cashFlowPeriodLast90Days;

  /// Period chip: current year to date (web YTD).
  ///
  /// In en, this message translates to:
  /// **'Year to date'**
  String get cashFlowPeriodCurrentYear;

  /// Period chip: last 365 days (web 365D).
  ///
  /// In en, this message translates to:
  /// **'Last 365 days'**
  String get cashFlowPeriodLast365Days;

  /// Summary label and segment label for income.
  ///
  /// In en, this message translates to:
  /// **'Income'**
  String get cashFlowIncome;

  /// Summary label and segment label for expenses.
  ///
  /// In en, this message translates to:
  /// **'Expenses'**
  String get cashFlowExpenses;

  /// Summary label for income minus expenses.
  ///
  /// In en, this message translates to:
  /// **'Net savings'**
  String get cashFlowNetSavings;

  /// Savings rate shown under net savings, e.g. '18.2% savings rate'.
  ///
  /// In en, this message translates to:
  /// **'{rate} savings rate'**
  String cashFlowSavingsRate(String rate);

  /// Section header for the expense category chart and list.
  ///
  /// In en, this message translates to:
  /// **'Expenses by category'**
  String get cashFlowExpensesByCategory;

  /// Section header for the income category chart and list.
  ///
  /// In en, this message translates to:
  /// **'Income by category'**
  String get cashFlowIncomeByCategory;

  /// Category row subtitle with its share of total expenses.
  ///
  /// In en, this message translates to:
  /// **'{percent} of expenses'**
  String cashFlowShareOfExpenses(String percent);

  /// Category row subtitle with its share of total income.
  ///
  /// In en, this message translates to:
  /// **'{percent} of income'**
  String cashFlowShareOfIncome(String percent);

  /// Empty state title when the period has no categorized cash flow.
  ///
  /// In en, this message translates to:
  /// **'No income or expenses in this period'**
  String get cashFlowEmpty;

  /// Empty state subtitle on the Cash Flow screen.
  ///
  /// In en, this message translates to:
  /// **'Try another period or pull to refresh.'**
  String get cashFlowEmptySubtitle;

  /// Shown in the category section when the expense side is empty.
  ///
  /// In en, this message translates to:
  /// **'No expenses in this period'**
  String get cashFlowNoExpenses;

  /// Shown in the category section when the income side is empty.
  ///
  /// In en, this message translates to:
  /// **'No income in this period'**
  String get cashFlowNoIncome;

  /// Error state title when the cash flow request fails.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load cash flow'**
  String get cashFlowLoadFailed;

  /// Error state message when the device is offline and no report is loaded.
  ///
  /// In en, this message translates to:
  /// **'You\'re offline. Cash flow is calculated by your Sure server, so it needs a connection.'**
  String get cashFlowOffline;

  /// Badge shown when the displayed report could not be refreshed.
  ///
  /// In en, this message translates to:
  /// **'Outdated'**
  String get cashFlowOutdated;

  /// Empty state of the category transactions screen.
  ///
  /// In en, this message translates to:
  /// **'No transactions in this period'**
  String get cashFlowTransactionsEmpty;

  /// Error state of the category transactions screen.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load transactions'**
  String get cashFlowTransactionsLoadFailed;

  /// Pill on a split parent in the transaction list.
  ///
  /// In en, this message translates to:
  /// **'Split'**
  String get splitBadge;

  /// Title of the split section on a split parent's detail screen.
  ///
  /// In en, this message translates to:
  /// **'Split entries'**
  String get splitSectionTitle;

  /// Description above the list of split children.
  ///
  /// In en, this message translates to:
  /// **'This transaction has been split into the following entries.'**
  String get splitSectionDescription;

  /// Title of the split section on a split child's detail screen.
  ///
  /// In en, this message translates to:
  /// **'Part of split'**
  String get splitChildTitle;

  /// Description shown on a split child's detail screen.
  ///
  /// In en, this message translates to:
  /// **'This entry is part of a split transaction. Edit the split to change it.'**
  String get splitChildDescription;

  /// Notice on the edit screen of a split child, whose fields are read-only.
  ///
  /// In en, this message translates to:
  /// **'Split entries can\'t be edited directly. Use Edit split below.'**
  String get splitChildEditLocked;

  /// Notice on the edit screen while the split lookup is pending or has failed; the form is read-only.
  ///
  /// In en, this message translates to:
  /// **'Checking whether this transaction is split. The fields stay locked until that finishes.'**
  String get splitStatusUnknownLocked;

  /// Category label for a split entry without a category.
  ///
  /// In en, this message translates to:
  /// **'(uncategorized)'**
  String get splitUncategorized;

  /// Button and section title that opens the split editor for an unsplit transaction.
  ///
  /// In en, this message translates to:
  /// **'Split transaction'**
  String get splitTransactionButton;

  /// Description of the split action on the detail screen.
  ///
  /// In en, this message translates to:
  /// **'Split this transaction into multiple entries with different categories and amounts.'**
  String get splitTransactionDescription;

  /// Button that opens the split editor for an existing split.
  ///
  /// In en, this message translates to:
  /// **'Edit split'**
  String get splitEditButton;

  /// Button that removes a split and restores the original transaction.
  ///
  /// In en, this message translates to:
  /// **'Unsplit'**
  String get splitUnsplitButton;

  /// Title of the unsplit confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'Unsplit transaction'**
  String get splitUnsplitTitle;

  /// Body of the unsplit confirmation dialog.
  ///
  /// In en, this message translates to:
  /// **'This will remove all split entries and restore the original transaction.'**
  String get splitUnsplitConfirm;

  /// Snackbar after a split is removed.
  ///
  /// In en, this message translates to:
  /// **'Transaction unsplit successfully'**
  String get splitUnsplitSuccess;

  /// Fallback snackbar when removing a split fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to unsplit transaction'**
  String get splitUnsplitFailed;

  /// Shown on the detail screen while offline, since splits need the server.
  ///
  /// In en, this message translates to:
  /// **'Connect to the internet to load or edit split details.'**
  String get splitOfflineNotice;

  /// Shown when the split details request fails.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load split details.'**
  String get splitLoadFailed;

  /// App bar title of the split editor when creating a split.
  ///
  /// In en, this message translates to:
  /// **'Split transaction'**
  String get splitEditorNewTitle;

  /// App bar title of the split editor when editing a split.
  ///
  /// In en, this message translates to:
  /// **'Edit split'**
  String get splitEditorEditTitle;

  /// Label for the parent transaction amount in the split editor.
  ///
  /// In en, this message translates to:
  /// **'Original amount'**
  String get splitEditorOriginalAmount;

  /// Heading of one row in the split editor.
  ///
  /// In en, this message translates to:
  /// **'Split #{number}'**
  String splitEditorRowLabel(int number);

  /// Label for a split row's name field.
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get splitEditorNameLabel;

  /// Placeholder for a split row's name field.
  ///
  /// In en, this message translates to:
  /// **'Split name'**
  String get splitEditorNamePlaceholder;

  /// Validation error for an empty split row name.
  ///
  /// In en, this message translates to:
  /// **'Name is required'**
  String get splitEditorNameRequired;

  /// Label for a split row's amount field.
  ///
  /// In en, this message translates to:
  /// **'Amount'**
  String get splitEditorAmountLabel;

  /// Helper text explaining the sign convention for split amounts.
  ///
  /// In en, this message translates to:
  /// **'Enter amounts in the same direction as the original transaction. Use a minus sign for a part that goes the other way.'**
  String get splitEditorAmountHelper;

  /// Validation error for an empty split amount.
  ///
  /// In en, this message translates to:
  /// **'Amount is required'**
  String get splitEditorAmountRequired;

  /// Validation error for an unparseable split amount.
  ///
  /// In en, this message translates to:
  /// **'Enter a valid amount'**
  String get splitEditorAmountInvalid;

  /// Validation error for a zero split amount.
  ///
  /// In en, this message translates to:
  /// **'Amount can\'t be zero'**
  String get splitEditorAmountZero;

  /// Validation error when a split amount has more decimals than the currency allows.
  ///
  /// In en, this message translates to:
  /// **'Use at most {decimals} decimal places'**
  String splitEditorAmountTooPrecise(int decimals);

  /// Label for a split row's category picker.
  ///
  /// In en, this message translates to:
  /// **'Category'**
  String get splitEditorCategoryLabel;

  /// Button that adds a row to the split editor.
  ///
  /// In en, this message translates to:
  /// **'Add split'**
  String get splitEditorAddRow;

  /// Tooltip for the button that removes a split row.
  ///
  /// In en, this message translates to:
  /// **'Remove split'**
  String get splitEditorRemoveRow;

  /// Label of the remaining-to-allocate indicator.
  ///
  /// In en, this message translates to:
  /// **'Remaining'**
  String get splitEditorRemaining;

  /// Shown while the split rows do not add up to the original amount.
  ///
  /// In en, this message translates to:
  /// **'Split amounts must equal the original transaction amount.'**
  String get splitEditorAmountsMustMatch;

  /// Save button label when creating a split.
  ///
  /// In en, this message translates to:
  /// **'Split transaction'**
  String get splitEditorSubmitNew;

  /// Save button label when editing a split.
  ///
  /// In en, this message translates to:
  /// **'Update split'**
  String get splitEditorSubmitEdit;

  /// Snackbar after a split is created.
  ///
  /// In en, this message translates to:
  /// **'Transaction split successfully'**
  String get splitEditorSaved;

  /// Snackbar after a split is updated.
  ///
  /// In en, this message translates to:
  /// **'Split updated successfully'**
  String get splitEditorUpdated;

  /// Fallback snackbar when saving a split fails.
  ///
  /// In en, this message translates to:
  /// **'Failed to save split'**
  String get splitEditorSaveFailed;

  /// Shown in the split editor while offline.
  ///
  /// In en, this message translates to:
  /// **'You\'re offline. Splits can only be saved while connected.'**
  String get splitEditorOffline;

  /// Snackbar when deleting a split parent or child directly.
  ///
  /// In en, this message translates to:
  /// **'Unsplit this transaction before deleting it.'**
  String get transactionsListSplitDeleteBlocked;

  /// Snackbar when a delete is blocked because the split lookup failed while online.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t check whether this transaction is split. Please try again.'**
  String get transactionsListSplitStatusUnknown;

  /// Display name for depository (bank) accounts.
  ///
  /// In en, this message translates to:
  /// **'Bank Account'**
  String get accountTypeDepository;

  /// Display name for credit card accounts.
  ///
  /// In en, this message translates to:
  /// **'Credit Card'**
  String get accountTypeCreditCard;

  /// Display name for investment accounts.
  ///
  /// In en, this message translates to:
  /// **'Investment'**
  String get accountTypeInvestment;

  /// Display name for loan accounts.
  ///
  /// In en, this message translates to:
  /// **'Loan'**
  String get accountTypeLoan;

  /// Display name for property accounts.
  ///
  /// In en, this message translates to:
  /// **'Property'**
  String get accountTypeProperty;

  /// Display name for vehicle accounts.
  ///
  /// In en, this message translates to:
  /// **'Vehicle'**
  String get accountTypeVehicle;

  /// Display name for crypto accounts.
  ///
  /// In en, this message translates to:
  /// **'Crypto'**
  String get accountTypeCrypto;

  /// Display name for other asset accounts.
  ///
  /// In en, this message translates to:
  /// **'Other Asset'**
  String get accountTypeOtherAsset;

  /// Display name for other liability accounts.
  ///
  /// In en, this message translates to:
  /// **'Other Liability'**
  String get accountTypeOtherLiability;

  /// Title of the net worth card on the dashboard.
  ///
  /// In en, this message translates to:
  /// **'Net Worth'**
  String get netWorthTitle;

  /// Badge on the net worth card when the cached balance sheet is stale.
  ///
  /// In en, this message translates to:
  /// **'Outdated'**
  String get netWorthOutdated;

  /// Title of the per-currency assets breakdown sheet.
  ///
  /// In en, this message translates to:
  /// **'Assets'**
  String get netWorthAssets;

  /// Title of the per-currency liabilities breakdown sheet.
  ///
  /// In en, this message translates to:
  /// **'Liabilities'**
  String get netWorthLiabilities;

  /// Badge on a transaction waiting to be synced.
  ///
  /// In en, this message translates to:
  /// **'Pending'**
  String get syncStatusPending;

  /// Screen-reader label for a transaction waiting to be synced.
  ///
  /// In en, this message translates to:
  /// **'Transaction pending sync'**
  String get syncStatusPendingSemantics;

  /// Badge on a transaction waiting to be deleted on the server.
  ///
  /// In en, this message translates to:
  /// **'Deleting'**
  String get syncStatusDeleting;

  /// Screen-reader label for a transaction waiting to be deleted.
  ///
  /// In en, this message translates to:
  /// **'Transaction pending deletion'**
  String get syncStatusDeletingSemantics;

  /// Badge on a transaction whose sync failed.
  ///
  /// In en, this message translates to:
  /// **'Failed'**
  String get syncStatusFailed;

  /// Screen-reader label for a transaction whose sync failed.
  ///
  /// In en, this message translates to:
  /// **'Sync failed'**
  String get syncStatusFailedSemantics;

  /// Title of the receipt capture screen and the add-receipt option.
  ///
  /// In en, this message translates to:
  /// **'Scan receipt'**
  String get receiptScanTitle;

  /// Button that opens the camera to photograph a receipt.
  ///
  /// In en, this message translates to:
  /// **'Take photo'**
  String get receiptTakePhoto;

  /// Button that picks receipt photos from the photo library.
  ///
  /// In en, this message translates to:
  /// **'Choose from gallery'**
  String get receiptChooseFromGallery;

  /// Hint under the receipt photos explaining the photo limit.
  ///
  /// In en, this message translates to:
  /// **'Up to {count} photos of one receipt. The first one is read; the others are attached to the transaction.'**
  String receiptMaxPhotos(int count);

  /// Label of the account picker on the receipt capture screen.
  ///
  /// In en, this message translates to:
  /// **'Paid from'**
  String get receiptAccountLabel;

  /// Shown under the empty account picker on the receipt capture screen once accounts have loaded.
  ///
  /// In en, this message translates to:
  /// **'There are no accounts to add this receipt to yet.'**
  String get receiptNoAccounts;

  /// Button that uploads the receipt photos.
  ///
  /// In en, this message translates to:
  /// **'Upload receipt'**
  String get receiptUpload;

  /// Confirmation after a receipt upload.
  ///
  /// In en, this message translates to:
  /// **'Receipt uploaded. Its transaction will be filled in shortly.'**
  String get receiptUploaded;

  /// Shown when the document scanner cannot be opened.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t open the scanner: {message}'**
  String receiptScannerFailed(String message);

  /// Shown when the photo gallery cannot be opened.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t open your photos: {message}'**
  String receiptGalleryFailed(String message);

  /// Error shown when a receipt upload fails.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t upload the receipt: {message}'**
  String receiptUploadFailed(String message);

  /// Shown when a receipt upload gets no answer in time. The server deduplicates retries from the same capture screen with the same photos and account only: changing either, or reopening the screen, starts a new upload.
  ///
  /// In en, this message translates to:
  /// **'The upload is taking too long and may still finish. Trying again now with the same photos and account is safe: the receipt won\'t be added twice. If you leave this screen, check the account before uploading the receipt again.'**
  String get receiptUploadTimedOut;

  /// Shown when a receipt upload's connection breaks or its answer can't be read, so the server may have the receipt. The server deduplicates retries from the same capture screen with the same photos and account only.
  ///
  /// In en, this message translates to:
  /// **'The upload was interrupted, so the receipt may or may not have arrived. Trying again now with the same photos and account is safe: the receipt won\'t be added twice. If you leave this screen, check the account before uploading the receipt again.'**
  String get receiptUploadInterrupted;

  /// Tooltip of the button that removes a selected receipt photo.
  ///
  /// In en, this message translates to:
  /// **'Remove photo'**
  String get receiptRemovePhoto;

  /// Option in the add menu that opens the new transaction form.
  ///
  /// In en, this message translates to:
  /// **'Transaction'**
  String get addTransactionOption;

  /// Badge on a transaction whose receipt is still being read.
  ///
  /// In en, this message translates to:
  /// **'Processing receipt…'**
  String get receiptProcessing;

  /// Badge on a transaction whose receipt needs the user to check it.
  ///
  /// In en, this message translates to:
  /// **'Needs review'**
  String get receiptNeedsReview;

  /// Badge on a transaction whose receipt couldn't be read.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t read the receipt'**
  String get receiptFailed;

  /// Heading of the receipt section on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Receipt'**
  String get receiptSectionTitle;

  /// Receipt review reason `access_lost` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'You can no longer add transactions to this account, so the receipt wasn\'t read.'**
  String get receiptReasonAccessLost;

  /// Receipt review reason `ai_unavailable` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'None of the AI models set up could read this receipt. Fill in the transaction yourself.'**
  String get receiptReasonAiUnavailable;

  /// Receipt review reason `currency_mismatch` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The receipt is in a different currency than the account, so it was not matched to a bank transaction.'**
  String get receiptReasonCurrencyMismatch;

  /// Receipt review reason `duplicate_receipt` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Another receipt on this account already records this payment.'**
  String get receiptReasonDuplicateReceipt;

  /// Receipt review reason `file_deleted` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The receipt\'s file was deleted before it could be read.'**
  String get receiptReasonFileDeleted;

  /// Receipt review reason `future_date` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The date read from the receipt is in the future.'**
  String get receiptReasonFutureDate;

  /// Receipt review reason `incomplete_reading` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Part of the receipt couldn\'t be read, for example a scanned page. Check the amounts.'**
  String get receiptReasonIncompleteReading;

  /// Receipt review reason `invalid_nip` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The tax ID read from the receipt is not valid.'**
  String get receiptReasonInvalidNip;

  /// Receipt review reason `items_total_mismatch` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The receipt items don\'t add up to the total.'**
  String get receiptReasonItemsTotalMismatch;

  /// Receipt review reason `negative_discount` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'A line on the receipt has a negative discount, so it wasn\'t split by category. Check the items.'**
  String get receiptReasonNegativeDiscount;

  /// Receipt review reason `missing_date` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The date could not be read.'**
  String get receiptReasonMissingDate;

  /// Receipt review reason `missing_total` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The total could not be read.'**
  String get receiptReasonMissingTotal;

  /// Receipt review reason `old_date` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The date read from the receipt is more than two years ago.'**
  String get receiptReasonOldDate;

  /// Receipt review reason `possible_duplicates` on the transaction screen: the receipt kept its own transaction because several bank transactions could be the payment, or merging would have dropped what the user changed.
  ///
  /// In en, this message translates to:
  /// **'This receipt couldn\'t be matched to a bank transaction automatically, so it was added as a transaction of its own. If the bank already has this payment, check which transaction is the extra one before deleting it.'**
  String get receiptReasonPossibleDuplicates;

  /// Receipt review reason `read_failed` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong while the receipt was read. Upload it again, or fill in the transaction yourself.'**
  String get receiptReasonReadFailed;

  /// Receipt review reason `split_after_booking` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'Split this receipt by category once the bank has booked the payment.'**
  String get receiptReasonSplitAfterBooking;

  /// Receipt review reason `split_after_review` on the transaction screen: the receipt has several categories but wasn't split automatically because its reading needs review.
  ///
  /// In en, this message translates to:
  /// **'This receipt has items in several categories. Check what was read, then split it by category.'**
  String get receiptReasonSplitAfterReview;

  /// Receipt review reason `too_many_attachments` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The matching bank transaction already has too many attachments.'**
  String get receiptReasonTooManyAttachments;

  /// Receipt review reason `transaction_deleted` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The receipt\'s transaction was deleted before the receipt was read.'**
  String get receiptReasonTransactionDeleted;

  /// Receipt review reason `unknown_currency` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The currency could not be read.'**
  String get receiptReasonUnknownCurrency;

  /// Receipt review reason `unusable_answer` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The AI model couldn\'t make sense of this receipt. Fill in the transaction yourself.'**
  String get receiptReasonUnusableAnswer;

  /// Receipt review reason `vat_total_mismatch` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The VAT summary doesn\'t add up to the total.'**
  String get receiptReasonVatTotalMismatch;

  /// Receipt review reason `zero_total` on the transaction screen.
  ///
  /// In en, this message translates to:
  /// **'The total read from the receipt is zero.'**
  String get receiptReasonZeroTotal;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'fr', 'sv'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'fr':
      return AppLocalizationsFr();
    case 'sv':
      return AppLocalizationsSv();
  }

  throw FlutterError(
      'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
      'an issue with the localizations generation tool. Please file an issue '
      'on GitHub with a reproducible sample app and the gen-l10n configuration '
      'that was used.');
}
