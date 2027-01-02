// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Ukrainian (`uk`).
class AppLocalizationsUk extends AppLocalizations {
  AppLocalizationsUk([String locale = 'uk']) : super(locale);

  @override
  String get appTitle => 'Sure Finances';

  @override
  String get commonCancel => 'Скасувати';

  @override
  String get commonSave => 'Зберегти';

  @override
  String get commonTryAgain => 'Спробувати ще раз';

  @override
  String get commonDelete => 'Видалити';

  @override
  String get commonAll => 'Усі';

  @override
  String get commonRefresh => 'Оновити';

  @override
  String get commonClose => 'Закрити';

  @override
  String get commonUndo => 'Скасувати';

  @override
  String get chatSuggestionNetWorth => 'Який зараз мій чистий капітал?';

  @override
  String get chatSuggestionSpending => 'Як змінилися мої витрати цього місяця?';

  @override
  String get chatSuggestionSavings => 'Як мені збільшити рівень заощаджень?';

  @override
  String get chatSuggestionExpenses =>
      'Які мої найбільші витрати останнім часом?';

  @override
  String get loginEmailLabel => 'Електронна пошта';

  @override
  String get loginEmailRequired => 'Введіть електронну пошту';

  @override
  String get loginEmailInvalid => 'Введіть дійсну електронну пошту';

  @override
  String get loginPasswordLabel => 'Пароль';

  @override
  String get loginPasswordRequired => 'Введіть пароль';

  @override
  String get loginSignIn => 'Увійти';

  @override
  String get loginSignInWithGoogle => 'Увійти за допомогою Google';

  @override
  String get loginMfaLabel => 'Код автентифікації';

  @override
  String get loginApiKeyLabel => 'API-ключ';

  @override
  String get navHome => 'Головна';

  @override
  String get navIntro => 'Вступ';

  @override
  String get navAssistant => 'Асистент';

  @override
  String get navMore => 'Більше';

  @override
  String get dashboardSyncError => 'Помилка синхронізації';

  @override
  String get dashboardSyncFailed =>
      'Не вдалося синхронізувати. Спробуйте ще раз.';

  @override
  String get dashboardRefreshing => 'Оновлення рахунків…';

  @override
  String get dashboardAccountsUpdated => 'Рахунки оновлено';

  @override
  String get dashboardSyncing => 'Синхронізація даних із сервера…';

  @override
  String get dashboardSynced => 'Синхронізовано';

  @override
  String get dashboardErrorLoadingAccounts => 'Не вдалося завантажити рахунки';

  @override
  String get dashboardNoAccounts => 'Рахунків ще немає';

  @override
  String get dashboardNoAccountsSubtitle =>
      'Додайте рахунки у вебзастосунку, щоб побачити їх тут.';

  @override
  String get dashboardFilterEmpty => 'Немає рахунків, що відповідають фільтру';

  @override
  String get chatListTitle => 'Чати';

  @override
  String get chatListNewChat => 'Новий чат';

  @override
  String get chatListEmpty => 'Чатів ще немає';

  @override
  String get chatListEmptySubtitle => 'Почніть розмову зі своїм ШІ-асистентом';

  @override
  String get chatListDeleteTitle => 'Видалити чат';

  @override
  String get chatConversationNewTitle => 'Нова розмова';

  @override
  String get chatConversationMessageHint =>
      'Запитайте будь-що про свої фінанси…';

  @override
  String chatConversationGreetingWithName(String firstName) {
    return 'Привіт, $firstName! Чим можу допомогти?';
  }

  @override
  String get chatConversationGreetingNoName => 'Привіт! Чим можу допомогти?';

  @override
  String get transactionFormNewTitle => 'Нова транзакція';

  @override
  String get transactionFormTypeLabel => 'Тип';

  @override
  String get transactionFormTypeExpense => 'Витрата';

  @override
  String get transactionFormTypeIncome => 'Дохід';

  @override
  String get transactionFormAmountLabel => 'Сума';

  @override
  String get transactionFormAmountRequired => 'Введіть суму';

  @override
  String get transactionFormAmountInvalid => 'Введіть дійсну суму';

  @override
  String get transactionFormDateLabel => 'Дата';

  @override
  String get transactionFormNameLabel => 'Назва';

  @override
  String get transactionFormCategoryLabel => 'Категорія';

  @override
  String get transactionEditTitle => 'Редагувати транзакцію';

  @override
  String get transactionEditNameLabel => 'Назва';

  @override
  String get transactionEditNameRequired => 'Введіть назву';

  @override
  String get transactionEditNotesLabel => 'Нотатки';

  @override
  String get transactionEditCategoryLabel => 'Категорія';

  @override
  String get transactionEditMerchantLabel => 'Продавець';

  @override
  String get transactionEditTagsLabel => 'Теги';

  @override
  String get transactionEditSaving => 'Збереження…';

  @override
  String get transactionsListDeleteTitle => 'Видалити транзакцію';

  @override
  String transactionsListDeleteSingleContent(String name) {
    return 'Видалити «$name»?';
  }

  @override
  String get transactionsListDeleteMultiTitle => 'Видалити транзакції';

  @override
  String get transactionsListDeleteMultiContent =>
      'Видалити вибрані транзакції?';

  @override
  String get transactionsListEmpty => 'Немає транзакцій';

  @override
  String get transactionsListAuthFailed =>
      'Помилка автентифікації: увійдіть ще раз';

  @override
  String get transactionsListNoTransactionsYet => 'Транзакцій ще немає';

  @override
  String get transactionsListEmptyAddFirst =>
      'Натисніть +, щоб додати першу транзакцію';

  @override
  String get transactionsListNoCategoryMatch =>
      'У цій категорії немає транзакцій';

  @override
  String get transactionsListRetry => 'Повторити';

  @override
  String get transactionsListDeletedSuccess => 'Транзакцію видалено';

  @override
  String get transactionsListSingleDeleteFailed =>
      'Не вдалося видалити транзакцію';

  @override
  String transactionsListDeletedMulti(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Видалено $count транзакції',
      many: 'Видалено $count транзакцій',
      few: 'Видалено $count транзакції',
      one: 'Видалено $count транзакцію',
    );
    return '$_temp0';
  }

  @override
  String get transactionsListDeleteFailed => 'Не вдалося видалити транзакції';

  @override
  String get transactionsListDeleteNoToken =>
      'Не вдалося видалити: немає токена доступу';

  @override
  String get transactionsListUndoTitle => 'Скасувати транзакцію';

  @override
  String get transactionsListUndoRemovePending =>
      'Видалити цю несинхронізовану транзакцію?';

  @override
  String get transactionsListUndoRestoreConfirm => 'Відновити цю транзакцію?';

  @override
  String get transactionsListUndoPendingRemoved =>
      'Несинхронізовану транзакцію видалено';

  @override
  String get transactionsListUndoRestored => 'Транзакцію відновлено';

  @override
  String get transactionsListUndoFailed => 'Не вдалося скасувати транзакцію';

  @override
  String get settingsSectionDisplay => 'Вигляд';

  @override
  String get settingsSectionConnection => 'Підключення';

  @override
  String get settingsSectionDataManagement => 'Керування даними';

  @override
  String get settingsSectionSecurity => 'Безпека';

  @override
  String get settingsSectionDangerZone => 'Небезпечна зона';

  @override
  String get settingsThemeLabel => 'Тема';

  @override
  String get settingsThemeSystem => 'Системна';

  @override
  String get settingsThemeLight => 'Світла';

  @override
  String get settingsThemeDark => 'Темна';

  @override
  String get settingsProxyHeadersLabel => 'Власні заголовки проксі';

  @override
  String get settingsPrivacyHideAmountsLabel => 'Приховати суми';

  @override
  String get settingsPrivacyHideAmountsContent =>
      'Маскувати грошові суми в усьому застосунку';

  @override
  String get settingsBiometricLabel => 'Біометричне блокування';

  @override
  String get settingsBiometricEnable => 'Увімкнути біометричне блокування?';

  @override
  String get settingsBiometricEnableContent =>
      'Вимагати біометричну автентифікацію під час повернення до застосунку.';

  @override
  String get settingsCheckForUpdates => 'Перевірити оновлення';

  @override
  String get settingsUpdateAvailableTitle => 'Доступне оновлення';

  @override
  String settingsUpdateAvailableContent(String version) {
    return 'Доступна версія: $version. Оновити зараз?';
  }

  @override
  String get settingsUpdateNewerVersionFallback => 'новіша';

  @override
  String get settingsUpdateNow => 'Оновити зараз';

  @override
  String get settingsNoUpdateAvailable => 'У вас найновіша версія.';

  @override
  String get settingsUpdateError => 'Не вдалося перевірити оновлення.';

  @override
  String get settingsClearDataTitle => 'Очистити всі дані';

  @override
  String get settingsClearDataContent =>
      'Усі дані, кешовані на пристрої, буде видалено. Даних на сервері це не торкнеться.';

  @override
  String get settingsClearData => 'Очистити дані';

  @override
  String get settingsClearDataSuccess => 'Локальні дані очищено';

  @override
  String get settingsDeleteAccountTitle => 'Видалити обліковий запис';

  @override
  String get settingsDeleteAccount => 'Видалити обліковий запис';

  @override
  String get settingsSignOutTitle => 'Вийти';

  @override
  String get settingsSignOutContent => 'Ви впевнені, що хочете вийти?';

  @override
  String get settingsSignOut => 'Вийти';

  @override
  String get settingsDebugLogs => 'Журнали налагодження';

  @override
  String get ssoOnboardingTitle => 'Прив’яжіть свій обліковий запис';

  @override
  String get ssoOnboardingTabLink => 'Прив’язати наявний';

  @override
  String get ssoOnboardingTabCreate => 'Створити новий';

  @override
  String get ssoOnboardingFirstNameLabel => 'Ім’я';

  @override
  String get ssoOnboardingLastNameLabel => 'Прізвище';

  @override
  String get ssoOnboardingLinkButton => 'Прив’язати обліковий запис';

  @override
  String get ssoOnboardingCreateButton => 'Створити обліковий запис';

  @override
  String get ssoOnboardingAcceptInvitation => 'Прийняти запрошення';

  @override
  String get calendarTitle => 'Календар рахунків';

  @override
  String get calendarAccountTypeSection => 'Тип рахунку';

  @override
  String get calendarSegmentAssets => 'Активи';

  @override
  String get calendarSegmentLiabilities => 'Зобов’язання';

  @override
  String get calendarSelectAccount => 'Виберіть рахунок';

  @override
  String get calendarMonthlyChange => 'Зміна за місяць';

  @override
  String get calendarNoTransactions => 'Цього дня транзакцій немає';

  @override
  String get moreCalendar => 'Календар рахунків';

  @override
  String get moreCalendarSubtitle =>
      'Зміни балансу за місяць для кожного рахунку';

  @override
  String get moreRecentTransactions => 'Останні транзакції';

  @override
  String get moreRecentTransactionsSubtitle =>
      'Останні транзакції з усіх рахунків';

  @override
  String get biometricTitle => 'Застосунок заблоковано';

  @override
  String get biometricSubtitle => 'Підтвердьте особу, щоб продовжити';

  @override
  String get biometricUnlock => 'Розблокувати';

  @override
  String get biometricAuthenticating => 'Автентифікація…';

  @override
  String get biometricLogOut => 'Вийти';

  @override
  String get backendConfigTitle => 'Налаштування';

  @override
  String get backendConfigSubtitle => 'Вкажіть URL свого сервера Sure';

  @override
  String get backendConfigExampleUrlsLabel => 'Приклади URL';

  @override
  String get backendConfigUrlLabel => 'URL сервера Sure';

  @override
  String get backendConfigUrlHint => 'https://app.sure.am';

  @override
  String get backendConfigProxyHeadersLabel => 'Власні заголовки проксі';

  @override
  String get backendConfigProxyHeadersSubtitle =>
      'Необов’язкові заголовки для зворотного проксі або шлюзу автентифікації';

  @override
  String backendConfigProxyHeadersCount(int count) {
    return 'Налаштовано: $count';
  }

  @override
  String get backendConfigTesting => 'Перевірка…';

  @override
  String get backendConfigTestButton => 'Перевірити з’єднання';

  @override
  String get backendConfigContinueButton => 'Продовжити';

  @override
  String get backendConfigChangeHint =>
      'Це можна змінити пізніше в налаштуваннях.';

  @override
  String get recentTransactionsTitle => 'Останні транзакції';

  @override
  String get recentTransactionsEmpty => 'Немає транзакцій';

  @override
  String get recentTransactionsDisplayLimit => 'Скільки показувати';

  @override
  String recentTransactionsShowN(int count) {
    return 'Показати $count';
  }

  @override
  String get recentTransactionsPullToRefresh => 'Потягніть, щоб оновити';

  @override
  String get logViewerTitle => 'Журнали налагодження';

  @override
  String get logViewerFilterAll => 'Усі';

  @override
  String get logViewerFilterInfo => 'Інформація';

  @override
  String get logViewerFilterWarning => 'Попередження';

  @override
  String get logViewerFilterError => 'Помилки';

  @override
  String get logViewerFilterDebug => 'Налагодження';

  @override
  String get logViewerAutoScrollEnable => 'Увімкнути автопрокручування';

  @override
  String get logViewerAutoScrollDisable => 'Вимкнути автопрокручування';

  @override
  String get logViewerCopyLogs => 'Копіювати журнали';

  @override
  String get logViewerClearLogs => 'Очистити журнали';

  @override
  String get logViewerLogsCopied => 'Журнали скопійовано в буфер обміну';

  @override
  String get logViewerEmpty => 'Записів ще немає';

  @override
  String get connectivityOffline => 'Ви не в мережі';

  @override
  String connectivityPendingSync(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count транзакції очікують синхронізації',
      many: '$count транзакцій очікують синхронізації',
      few: '$count транзакції очікують синхронізації',
      one: '$count транзакція очікує синхронізації',
    );
    return '$_temp0';
  }

  @override
  String get connectivitySyncNow => 'Синхронізувати';

  @override
  String get proxyHeadersAddHeader => 'Додати заголовок';

  @override
  String get proxyHeadersNameLabel => 'Назва заголовка';

  @override
  String get proxyHeadersNameHint => 'X-Auth-Token';

  @override
  String get proxyHeadersValueLabel => 'Значення заголовка';

  @override
  String get proxyHeadersRemove => 'Видалити заголовок';

  @override
  String get accountDetailRefreshTooltip => 'Оновити дані рахунку';

  @override
  String get accountDetailRecentBalanceHistory => 'Недавня історія балансу';

  @override
  String get accountDetailTopHoldings => 'Основні активи';

  @override
  String get accountDetailHoldingFallback => 'Актив';

  @override
  String accountDetailCashChip(String amount) {
    return 'Готівка $amount';
  }

  @override
  String get biometricLockFailedRetry =>
      'Не вдалося підтвердити особу. Натисніть «Розблокувати», щоб спробувати ще раз.';

  @override
  String get settingsBiometricVerifyReason =>
      'Підтвердьте біометрію, щоб увімкнути блокування застосунку';

  @override
  String get settingsBiometricFailed =>
      'Не вдалося пройти біометричну автентифікацію.';

  @override
  String get settingsUpdateOpenStoreError =>
      'Не вдалося відкрити посилання на магазин';

  @override
  String get settingsClearDataFailed => 'Не вдалося очистити локальні дані.';

  @override
  String get settingsClearDataSuccessDetailed =>
      'Локальні дані очищено. Потягніть, щоб синхронізувати їх із сервером.';

  @override
  String get settingsContactOpenLinkError => 'Не вдалося відкрити посилання';

  @override
  String get settingsResetAccountContent =>
      'Скидання видалить усі ваші рахунки, категорії, продавців, теги та інші дані, але збереже обліковий запис користувача.\n\nЦю дію неможливо скасувати. Ви впевнені?';

  @override
  String get settingsResetAccount => 'Скинути обліковий запис';

  @override
  String get settingsResetAccountInitiated =>
      'Скидання облікового запису розпочато. Це може тривати певний час.';

  @override
  String get settingsResetAccountFailed => 'Не вдалося скинути обліковий запис';

  @override
  String get settingsDeleteAccountConfirmContent =>
      'Видалення облікового запису назавжди знищить усі ваші дані. Цю дію неможливо скасувати.\n\nВи впевнені, що хочете видалити обліковий запис?';

  @override
  String get settingsDeleteAccountFailed =>
      'Не вдалося видалити обліковий запис';

  @override
  String get settingsProxyHeadersNote =>
      'Застосунок надсилає заголовки разом із запитами до API. Сторінки SSO у зовнішньому браузері можуть їх не отримати.';

  @override
  String get settingsProxyHeadersSaved => 'Власні заголовки проксі збережено';

  @override
  String get settingsProxyHeadersSaveFailed =>
      'Не вдалося зберегти власні заголовки проксі.';

  @override
  String settingsAppVersion(String version) {
    return 'Версія застосунку: $version';
  }

  @override
  String get settingsCheckForUpdatesSubtitle => 'Дізнатися, чи є новіша версія';

  @override
  String get settingsContactUs => 'Зв’язатися з нами';

  @override
  String get settingsDebugLogsSemantics => 'Відкрити журнали налагодження';

  @override
  String get settingsDebugLogsSubtitle =>
      'Переглянути діагностичні журнали застосунку';

  @override
  String get settingsGroupByAccountType => 'Групувати за типом рахунку';

  @override
  String get settingsGroupByAccountTypeSubtitle =>
      'Групувати рахунки за типом (криптовалюта, банк тощо)';

  @override
  String get settingsProxyHeadersTileTitle => 'Власні заголовки проксі';

  @override
  String get settingsProxyHeadersTileSubtitleEmpty =>
      'Необов’язкові заголовки для зворотного проксі або шлюзу автентифікації';

  @override
  String settingsProxyHeadersTileSubtitleCount(int count) {
    return 'Налаштовано: $count';
  }

  @override
  String get settingsClearDataTileSubtitle =>
      'Видалити всі кешовані транзакції та рахунки';

  @override
  String get settingsResetAccountTileSubtitle =>
      'Видалити всі рахунки, категорії, продавців і теги, але зберегти обліковий запис користувача';

  @override
  String get settingsDeleteAccountTileSubtitle =>
      'Назавжди видалити всі ваші дані. Цю дію неможливо скасувати.';

  @override
  String get settingsUserFallback => 'Користувач';

  @override
  String chatListDeleteMultiContent(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Видалити $count чату? Цю дію неможливо скасувати.',
      many: 'Видалити $count чатів? Цю дію неможливо скасувати.',
      few: 'Видалити $count чати? Цю дію неможливо скасувати.',
      one: 'Видалити $count чат? Цю дію неможливо скасувати.',
    );
    return '$_temp0';
  }

  @override
  String get chatListDeletedSuccess => 'Чати видалено';

  @override
  String get chatListDeleteFailed => 'Не вдалося видалити чати';

  @override
  String get chatListIncomplete =>
      'Деяких чатів може бракувати. Список завантажився не повністю.';

  @override
  String get chatListError => 'Не вдалося завантажити чати';

  @override
  String get chatListJustNow => 'Щойно';

  @override
  String chatListDeleteSingleContent(String title) {
    return 'Видалити «$title»?';
  }

  @override
  String get loginSignUpOpenError => 'Не вдалося відкрити сторінку реєстрації';

  @override
  String get loginApiKeyDialogTitle => 'Вхід за API-ключем';

  @override
  String get loginApiKeyDialogBody => 'Введіть свій API-ключ, щоб увійти.';

  @override
  String get loginApiKeyInvalid => 'Недійсний API-ключ';

  @override
  String get loginApiKeySignIn => 'Увійти';

  @override
  String get loginDemoOrSignUpPrefix => 'Демо-запис або ';

  @override
  String get loginSignUpLink => 'реєстрація';

  @override
  String get loginSignUpSuffix => '!';

  @override
  String get loginMfaInfo =>
      'Двофакторну автентифікацію ввімкнено. Введіть код.';

  @override
  String get loginMfaCodeRequired => 'Введіть код автентифікації';

  @override
  String get loginOrDivider => 'або';

  @override
  String get loginServerUrlHeading => 'URL сервера Sure:';

  @override
  String get loginApiKeyLoginButton => 'Вхід за API-ключем';

  @override
  String get loginBackendSettingsTooltip => 'Налаштування сервера';

  @override
  String get transactionEditSessionExpired =>
      'Сеанс завершився. Увійдіть ще раз.';

  @override
  String get transactionEditUpdated => 'Транзакцію оновлено';

  @override
  String get transactionEditUpdateFailed => 'Не вдалося оновити транзакцію';

  @override
  String transactionEditNameMaxLength(int max) {
    return 'Максимальна довжина назви в символах: $max';
  }

  @override
  String get transactionEditNameInvalidChars =>
      'Назва містить непідтримувані символи';

  @override
  String transactionEditNotesMaxLength(int max) {
    return 'Максимальна довжина нотаток у символах: $max';
  }

  @override
  String get transactionEditNotesInvalidChars =>
      'Нотатки містять непідтримувані символи';

  @override
  String get transactionEditNoCategory => 'Без категорії';

  @override
  String get transactionEditCurrentCategory => 'Поточна категорія';

  @override
  String get transactionEditNoMerchant => 'Без продавця';

  @override
  String get transactionEditCurrentMerchant => 'Поточний продавець';

  @override
  String get transactionEditNoTags => 'Немає доступних тегів';

  @override
  String get transactionEditUnknownTag => 'Невідомий тег';

  @override
  String get transactionEditSyncedOnly =>
      'З мобільного застосунку можна редагувати лише синхронізовані транзакції.';

  @override
  String get transactionEditCategoryHelper => 'Виберіть іншу категорію';

  @override
  String get transactionEditMerchantHelper => 'Виберіть іншого продавця';

  @override
  String get transactionFormSessionExpired =>
      'Сеанс завершився. Увійдіть ще раз.';

  @override
  String get transactionFormAmountRequiredPrompt => 'Введіть суму';

  @override
  String get transactionFormAmountInvalidNumber => 'Введіть дійсне число';

  @override
  String get transactionFormAmountTooSmall => 'Сума має бути більшою за 0';

  @override
  String get transactionFormCreateSuccessOnline => 'Транзакцію створено';

  @override
  String get transactionFormCreateSuccessOffline =>
      'Транзакцію збережено (синхронізується, коли з’явиться мережа)';

  @override
  String get transactionFormCreateFailed => 'Не вдалося створити транзакцію';

  @override
  String transactionFormGenericError(String error) {
    return 'Помилка: $error';
  }

  @override
  String get transactionFormLess => 'Менше';

  @override
  String get transactionFormMore => 'Більше';

  @override
  String get transactionFormDateHelper =>
      'Необов’язково (за замовчуванням: сьогодні)';

  @override
  String get transactionFormNameHelper =>
      'Необов’язково (за замовчуванням: SureApp)';

  @override
  String get transactionFormCategoryLoading => 'Завантаження категорій…';

  @override
  String get transactionFormCategoryHelper => 'Необов’язково';

  @override
  String get transactionFormNoCategory => 'Без категорії';

  @override
  String get transactionFormCreateButton => 'Створити транзакцію';

  @override
  String get transactionFormAmountHelper => 'Обов’язково';

  @override
  String get logViewerClearConfirm => 'Очистити всі журнали?';

  @override
  String get logViewerClear => 'Очистити';

  @override
  String get chatConversationEditTitle => 'Редагувати назву';

  @override
  String get chatConversationTitleLabel => 'Назва чату';

  @override
  String get chatConversationRefreshTooltip => 'Оновити';

  @override
  String get chatConversationLoadError => 'Не вдалося завантажити чат';

  @override
  String get navEnableAiChatTitle => 'Увімкнути ШІ-чат?';

  @override
  String get navEnableAiChatContent =>
      'ШІ-чат зараз вимкнено в налаштуваннях вашого облікового запису. Увімкнути його?';

  @override
  String get navEnableAiChatNotNow => 'Не зараз';

  @override
  String get navEnableAiChatConfirm => 'Увімкнути ШІ';

  @override
  String get navEnableAiChatFailed => 'Зараз не вдалося ввімкнути ШІ.';

  @override
  String get transactionsListEditTooltip => 'Редагувати транзакцію';

  @override
  String get transactionsCategoryUncategorized => 'Без категорії';

  @override
  String get transactionsCategoryTransfer => 'Переказ';

  @override
  String get transactionsCategoryPayment => 'Платіж';

  @override
  String get connectivitySignInToSync =>
      'Увійдіть, щоб синхронізувати транзакції';

  @override
  String get connectivitySyncSuccess => 'Транзакції синхронізовано';

  @override
  String get connectivitySyncFailed =>
      'Не вдалося синхронізувати транзакції. Спробуйте ще раз.';

  @override
  String get connectivityAuthFailed =>
      'Не вдалося пройти автентифікацію. Спробуйте ще раз.';

  @override
  String ssoOnboardingSignedInAs(String email) {
    return 'Ви увійшли як $email';
  }

  @override
  String get ssoOnboardingGoogleVerified =>
      'Обліковий запис Google підтверджено';

  @override
  String get ssoOnboardingLinkCredentialsNote =>
      'Введіть дані наявного облікового запису, щоб прив’язати його до входу через Google.';

  @override
  String get ssoOnboardingPendingInvitationNote =>
      'На вас чекає запрошення. Прийміть його, щоб приєднатися до наявного домогосподарства.';

  @override
  String get ssoOnboardingCreateIdentityNote =>
      'Створіть новий обліковий запис на основі свого профілю Google.';

  @override
  String get ssoOnboardingFirstNameRequired => 'Введіть ім’я';

  @override
  String get ssoOnboardingLastNameRequired => 'Введіть прізвище';

  @override
  String get backendConfigTimeout =>
      'Час очікування з’єднання минув. Перевірте URL та спробуйте ще раз.';

  @override
  String get backendConfigSuccess => 'З’єднання встановлено!';

  @override
  String backendConfigServerError(int code) {
    return 'Сервер відповів зі статусом $code. Перевірте, чи це сервер Sure.';
  }

  @override
  String backendConfigConnectionFailed(String error) {
    return 'Не вдалося підключитися: $error';
  }

  @override
  String backendConfigSaveFailed(String error) {
    return 'Не вдалося зберегти URL: $error';
  }

  @override
  String get backendConfigUrlRequired => 'Введіть URL сервера';

  @override
  String get backendConfigUrlScheme =>
      'URL має починатися з http:// або https://';

  @override
  String get backendConfigUrlInvalid => 'Введіть дійсний URL';

  @override
  String get backendConfigHeadersHelp =>
      'Застосунок надсилає заголовки разом із запитами до API. Сторінки SSO у зовнішньому браузері можуть їх не отримати.';

  @override
  String get recentTransactionsUnknownAccount => 'Невідомий рахунок';

  @override
  String get accountDetailUnavailable => 'Дані рахунку тимчасово недоступні';

  @override
  String chatListMinutesAgo(int minutes) {
    return '$minutes хв тому';
  }

  @override
  String chatListHoursAgo(int hours) {
    return '$hours год тому';
  }

  @override
  String chatListDaysAgo(int days) {
    return '$days дн. тому';
  }

  @override
  String get chatConversationStartFailed =>
      'Не вдалося почати розмову. Спробуйте ще раз.';

  @override
  String get moreBudgets => 'Бюджети';

  @override
  String get moreBudgetsSubtitle =>
      'Заплановані та фактичні витрати за категоріями';

  @override
  String get budgetsTitle => 'Бюджети';

  @override
  String get budgetsPreviousMonth => 'Попередній місяць';

  @override
  String get budgetsNextMonth => 'Наступний місяць';

  @override
  String get budgetsBudgeted => 'Заплановано';

  @override
  String get budgetsActual => 'Фактично';

  @override
  String get budgetsRemaining => 'Залишилося';

  @override
  String get budgetsIncome => 'Дохід';

  @override
  String budgetsExpectedIncome(String amount) {
    return 'Очікується $amount';
  }

  @override
  String budgetsOfAmount(String amount) {
    return 'з $amount';
  }

  @override
  String budgetsAmountLeft(String amount) {
    return 'Залишилося $amount';
  }

  @override
  String budgetsOverBy(String amount) {
    return 'Перевищено на $amount';
  }

  @override
  String budgetsRolledOver(String amount) {
    return '+$amount перенесено';
  }

  @override
  String get budgetsSharedBudget => 'Спільний бюджет';

  @override
  String get budgetsNoLimit => 'Без бюджету';

  @override
  String get budgetsCategoriesTitle => 'Категорії';

  @override
  String budgetsFilterOverBudget(int count) {
    return 'Понад бюджет ($count)';
  }

  @override
  String get budgetsOverBudget => 'Понад бюджет';

  @override
  String get budgetsNearLimit => 'Близько до ліміту';

  @override
  String budgetsBudgetNumber(int number) {
    return 'Бюджет $number';
  }

  @override
  String budgetsNoBudgetTitle(String month) {
    return 'Немає бюджету: $month';
  }

  @override
  String get budgetsNoBudgetMessage =>
      'Бюджети створюються у вебверсії Sure. Відкрийте там «Бюджети», щоб налаштувати бюджет на цей місяць.';

  @override
  String get budgetsNotSetUpMessage =>
      'Ліміти витрат на цей місяць ще не задано. Налаштуйте їх у вебверсії Sure.';

  @override
  String get budgetsNoCategories =>
      'Цього місяця немає категорій із бюджетом чи витрат.';

  @override
  String get budgetsOfflineTitle => 'Ви не в мережі';

  @override
  String get budgetsOfflineMessage =>
      'Підключіться до інтернету, щоб завантажити бюджет на цей місяць.';

  @override
  String get budgetsOfflineCached =>
      'Немає мережі. Показано раніше завантажені дані.';

  @override
  String get budgetsRefreshFailed =>
      'Не вдалося оновити. Показано раніше завантажені дані.';

  @override
  String get budgetsLoadFailed => 'Не вдалося завантажити бюджети';

  @override
  String get budgetsSessionExpired => 'Ваш сеанс завершився. Увійдіть ще раз.';

  @override
  String budgetCategoryTransactionsEmpty(String month) {
    return 'Немає транзакцій у цій категорії: $month.';
  }

  @override
  String get budgetCategoryTransactionsLoadMore => 'Завантажити ще';

  @override
  String get budgetCategoryTransactionsLoadFailed =>
      'Не вдалося завантажити транзакції';

  @override
  String get moreCashFlow => 'Грошовий потік';

  @override
  String get moreCashFlowSubtitle =>
      'Доходи, витрати й заощадження за категоріями';

  @override
  String get cashFlowTitle => 'Грошовий потік';

  @override
  String get cashFlowPeriodCurrentMonth => 'Цей місяць';

  @override
  String get cashFlowPeriodLastMonth => 'Минулий місяць';

  @override
  String get cashFlowPeriodLast30Days => 'Останні 30 днів';

  @override
  String get cashFlowPeriodLast90Days => 'Останні 90 днів';

  @override
  String get cashFlowPeriodCurrentYear => 'Від початку року';

  @override
  String get cashFlowPeriodLast365Days => 'Останні 365 днів';

  @override
  String get cashFlowIncome => 'Доходи';

  @override
  String get cashFlowExpenses => 'Витрати';

  @override
  String get cashFlowNetSavings => 'Чисті заощадження';

  @override
  String cashFlowSavingsRate(String rate) {
    return 'Рівень заощаджень $rate';
  }

  @override
  String get cashFlowExpensesByCategory => 'Витрати за категоріями';

  @override
  String get cashFlowIncomeByCategory => 'Доходи за категоріями';

  @override
  String cashFlowShareOfExpenses(String percent) {
    return '$percent витрат';
  }

  @override
  String cashFlowShareOfIncome(String percent) {
    return '$percent доходів';
  }

  @override
  String get cashFlowEmpty => 'За цей період немає доходів чи витрат';

  @override
  String get cashFlowEmptySubtitle =>
      'Виберіть інший період або потягніть, щоб оновити.';

  @override
  String get cashFlowNoExpenses => 'За цей період немає витрат';

  @override
  String get cashFlowNoIncome => 'За цей період немає доходів';

  @override
  String get cashFlowLoadFailed => 'Не вдалося завантажити грошовий потік';

  @override
  String get cashFlowOffline =>
      'Ви не в мережі. Грошовий потік обчислює ваш сервер Sure, тому потрібне з’єднання.';

  @override
  String get cashFlowOutdated => 'Застаріло';

  @override
  String get cashFlowTransactionsEmpty => 'За цей період немає транзакцій';

  @override
  String get cashFlowTransactionsLoadFailed =>
      'Не вдалося завантажити транзакції';

  @override
  String get splitBadge => 'Розділено';

  @override
  String get splitSectionTitle => 'Частини транзакції';

  @override
  String get splitSectionDescription =>
      'Цю транзакцію розділено на такі частини.';

  @override
  String get splitChildTitle => 'Частина розділеної транзакції';

  @override
  String get splitChildDescription =>
      'Цей запис є частиною розділеної транзакції. Щоб змінити його, відредагуйте розділення.';

  @override
  String get splitChildEditLocked =>
      'Частини не можна редагувати напряму. Скористайтеся кнопкою «Редагувати розділення» нижче.';

  @override
  String get splitStatusUnknownLocked =>
      'Перевіряємо, чи розділено цю транзакцію. До завершення перевірки поля заблоковано.';

  @override
  String get splitUncategorized => '(без категорії)';

  @override
  String get splitTransactionButton => 'Розділити транзакцію';

  @override
  String get splitTransactionDescription =>
      'Розділіть цю транзакцію на кілька частин із різними категоріями та сумами.';

  @override
  String get splitEditButton => 'Редагувати розділення';

  @override
  String get splitUnsplitButton => 'Об’єднати';

  @override
  String get splitUnsplitTitle => 'Об’єднати транзакцію';

  @override
  String get splitUnsplitConfirm =>
      'Усі частини буде видалено, а початкову транзакцію відновлено.';

  @override
  String get splitUnsplitSuccess => 'Транзакцію об’єднано';

  @override
  String get splitUnsplitFailed => 'Не вдалося об’єднати транзакцію';

  @override
  String get splitOfflineNotice =>
      'Підключіться до інтернету, щоб завантажити або змінити розділення.';

  @override
  String get splitLoadFailed => 'Не вдалося завантажити дані розділення.';

  @override
  String get splitEditorNewTitle => 'Розділити транзакцію';

  @override
  String get splitEditorEditTitle => 'Редагувати розділення';

  @override
  String get splitEditorOriginalAmount => 'Початкова сума';

  @override
  String splitEditorRowLabel(int number) {
    return 'Частина №$number';
  }

  @override
  String get splitEditorNameLabel => 'Назва';

  @override
  String get splitEditorNamePlaceholder => 'Назва частини';

  @override
  String get splitEditorNameRequired => 'Введіть назву';

  @override
  String get splitEditorAmountLabel => 'Сума';

  @override
  String get splitEditorAmountHelper =>
      'Вводьте суми в тому ж напрямку, що й початкова транзакція. Для частини з протилежним напрямком поставте знак мінус.';

  @override
  String get splitEditorAmountRequired => 'Введіть суму';

  @override
  String get splitEditorAmountInvalid => 'Введіть дійсну суму';

  @override
  String get splitEditorAmountZero => 'Сума не може дорівнювати нулю';

  @override
  String splitEditorAmountTooPrecise(int decimals) {
    return 'Максимальна кількість знаків після коми: $decimals';
  }

  @override
  String get splitEditorCategoryLabel => 'Категорія';

  @override
  String get splitEditorAddRow => 'Додати частину';

  @override
  String get splitEditorRemoveRow => 'Видалити частину';

  @override
  String get splitEditorRemaining => 'Залишилося';

  @override
  String get splitEditorAmountsMustMatch =>
      'Сума частин має дорівнювати сумі початкової транзакції.';

  @override
  String get splitEditorSubmitNew => 'Розділити транзакцію';

  @override
  String get splitEditorSubmitEdit => 'Оновити розділення';

  @override
  String get splitEditorSaved => 'Транзакцію розділено';

  @override
  String get splitEditorUpdated => 'Розділення оновлено';

  @override
  String get splitEditorSaveFailed => 'Не вдалося зберегти розділення';

  @override
  String get splitEditorOffline =>
      'Ви не в мережі. Зберегти розділення можна лише за наявності з’єднання.';

  @override
  String get transactionsListSplitDeleteBlocked =>
      'Об’єднайте цю транзакцію, перш ніж видаляти її.';

  @override
  String get transactionsListSplitStatusUnknown =>
      'Не вдалося перевірити, чи розділено цю транзакцію. Спробуйте ще раз.';

  @override
  String get accountTypeDepository => 'Банківський рахунок';

  @override
  String get accountTypeCreditCard => 'Кредитна картка';

  @override
  String get accountTypeInvestment => 'Інвестиції';

  @override
  String get accountTypeLoan => 'Позика';

  @override
  String get accountTypeProperty => 'Нерухомість';

  @override
  String get accountTypeVehicle => 'Транспортний засіб';

  @override
  String get accountTypeCrypto => 'Криптовалюта';

  @override
  String get accountTypeOtherAsset => 'Інший актив';

  @override
  String get accountTypeOtherLiability => 'Інше зобов’язання';

  @override
  String get netWorthTitle => 'Чистий капітал';

  @override
  String get netWorthOutdated => 'Застаріло';

  @override
  String get netWorthAssets => 'Активи';

  @override
  String get netWorthLiabilities => 'Зобов’язання';

  @override
  String get syncStatusPending => 'Очікує';

  @override
  String get syncStatusPendingSemantics => 'Транзакція очікує синхронізації';

  @override
  String get syncStatusDeleting => 'Видалення';

  @override
  String get syncStatusDeletingSemantics => 'Транзакція очікує видалення';

  @override
  String get syncStatusFailed => 'Помилка';

  @override
  String get syncStatusFailedSemantics => 'Не вдалося синхронізувати';
}
