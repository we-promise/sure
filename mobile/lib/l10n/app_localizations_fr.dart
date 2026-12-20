// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for French (`fr`).
class AppLocalizationsFr extends AppLocalizations {
  AppLocalizationsFr([String locale = 'fr']) : super(locale);

  @override
  String get appTitle => 'Sure Finances';

  @override
  String get commonCancel => 'Annuler';

  @override
  String get commonSave => 'Enregistrer';

  @override
  String get commonTryAgain => 'Réessayer';

  @override
  String get commonDelete => 'Supprimer';

  @override
  String get commonAll => 'Tout';

  @override
  String get commonRefresh => 'Actualiser';

  @override
  String get commonClose => 'Fermer';

  @override
  String get commonUndo => 'Annuler';

  @override
  String get chatSuggestionNetWorth => 'Quel est mon patrimoine net actuel ?';

  @override
  String get chatSuggestionSpending =>
      'Comment mes dépenses ont-elles évolué ce mois-ci ?';

  @override
  String get chatSuggestionSavings => 'Comment améliorer mon taux d\'épargne ?';

  @override
  String get chatSuggestionExpenses =>
      'Quelles sont mes plus grosses dépenses ces derniers temps ?';

  @override
  String get loginEmailLabel => 'Adresse e-mail';

  @override
  String get loginEmailRequired => 'L\'adresse e-mail est obligatoire';

  @override
  String get loginEmailInvalid => 'Saisissez une adresse e-mail valide';

  @override
  String get loginPasswordLabel => 'Mot de passe';

  @override
  String get loginPasswordRequired => 'Le mot de passe est obligatoire';

  @override
  String get loginSignIn => 'Se connecter';

  @override
  String get loginSignInWithGoogle => 'Se connecter avec Google';

  @override
  String get loginMfaLabel => 'Code de vérification';

  @override
  String get loginApiKeyLabel => 'Clé d\'API';

  @override
  String get navHome => 'Accueil';

  @override
  String get navIntro => 'Découverte';

  @override
  String get navAssistant => 'Assistant';

  @override
  String get navMore => 'Plus';

  @override
  String get dashboardSyncError => 'Échec de la synchronisation';

  @override
  String get dashboardSyncFailed => 'La synchronisation a échoué. Réessayez.';

  @override
  String get dashboardRefreshing => 'Actualisation des comptes…';

  @override
  String get dashboardAccountsUpdated => 'Comptes mis à jour';

  @override
  String get dashboardSyncing => 'Synchronisation des données avec le serveur…';

  @override
  String get dashboardSynced => 'Synchronisé';

  @override
  String get dashboardErrorLoadingAccounts =>
      'Impossible de charger les comptes';

  @override
  String get dashboardNoAccounts => 'Aucun compte pour l\'instant';

  @override
  String get dashboardNoAccountsSubtitle =>
      'Ajoutez des comptes sur le site pour les voir ici.';

  @override
  String get dashboardFilterEmpty =>
      'Aucun compte ne correspond au filtre actuel';

  @override
  String get chatListTitle => 'Conversations';

  @override
  String get chatListNewChat => 'Nouvelle conversation';

  @override
  String get chatListEmpty => 'Aucune conversation pour l\'instant';

  @override
  String get chatListEmptySubtitle =>
      'Commencez une conversation avec votre assistant IA';

  @override
  String get chatListDeleteTitle => 'Supprimer la conversation';

  @override
  String get chatConversationNewTitle => 'Nouvelle conversation';

  @override
  String get chatConversationMessageHint =>
      'Posez une question sur vos finances…';

  @override
  String chatConversationGreetingWithName(String firstName) {
    return 'Bonjour $firstName, comment puis-je vous aider ?';
  }

  @override
  String get chatConversationGreetingNoName =>
      'Bonjour, comment puis-je vous aider ?';

  @override
  String get transactionFormNewTitle => 'Nouvelle transaction';

  @override
  String get transactionFormTypeLabel => 'Type';

  @override
  String get transactionFormTypeExpense => 'Dépense';

  @override
  String get transactionFormTypeIncome => 'Revenu';

  @override
  String get transactionFormAmountLabel => 'Montant';

  @override
  String get transactionFormAmountRequired => 'Le montant est obligatoire';

  @override
  String get transactionFormAmountInvalid => 'Saisissez un montant valide';

  @override
  String get transactionFormDateLabel => 'Date';

  @override
  String get transactionFormNameLabel => 'Nom';

  @override
  String get transactionFormCategoryLabel => 'Catégorie';

  @override
  String get transactionEditTitle => 'Modifier la transaction';

  @override
  String get transactionEditNameLabel => 'Nom';

  @override
  String get transactionEditNameRequired => 'Le nom est obligatoire';

  @override
  String get transactionEditNotesLabel => 'Notes';

  @override
  String get transactionEditCategoryLabel => 'Catégorie';

  @override
  String get transactionEditMerchantLabel => 'Marchand';

  @override
  String get transactionEditTagsLabel => 'Étiquettes';

  @override
  String get transactionEditSaving => 'Enregistrement…';

  @override
  String get transactionsListDeleteTitle => 'Supprimer la transaction';

  @override
  String transactionsListDeleteSingleContent(String name) {
    return 'Voulez-vous vraiment supprimer « $name » ?';
  }

  @override
  String get transactionsListDeleteMultiTitle => 'Supprimer les transactions';

  @override
  String get transactionsListDeleteMultiContent =>
      'Voulez-vous vraiment supprimer les transactions sélectionnées ?';

  @override
  String get transactionsListEmpty => 'Aucune transaction';

  @override
  String get transactionsListAuthFailed =>
      'Échec de la connexion : reconnectez-vous';

  @override
  String get transactionsListNoTransactionsYet =>
      'Aucune transaction pour l\'instant';

  @override
  String get transactionsListEmptyAddFirst =>
      'Touchez + pour ajouter votre première transaction';

  @override
  String get transactionsListNoCategoryMatch =>
      'Aucune transaction dans cette catégorie';

  @override
  String get transactionsListRetry => 'Réessayer';

  @override
  String get transactionsListDeletedSuccess => 'Transaction supprimée';

  @override
  String get transactionsListSingleDeleteFailed =>
      'Impossible de supprimer la transaction';

  @override
  String transactionsListDeletedMulti(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count transactions supprimées',
      one: '$count transaction supprimée',
    );
    return '$_temp0';
  }

  @override
  String get transactionsListDeleteFailed =>
      'Impossible de supprimer les transactions';

  @override
  String get transactionsListDeleteNoToken =>
      'Suppression impossible : vous n\'êtes plus connecté';

  @override
  String get transactionsListUndoTitle => 'Annuler la modification';

  @override
  String get transactionsListUndoRemovePending =>
      'Retirer cette transaction en attente ?';

  @override
  String get transactionsListUndoRestoreConfirm =>
      'Rétablir cette transaction ?';

  @override
  String get transactionsListUndoPendingRemoved =>
      'Transaction en attente retirée';

  @override
  String get transactionsListUndoRestored => 'Transaction rétablie';

  @override
  String get transactionsListUndoFailed =>
      'Impossible d\'annuler la modification';

  @override
  String get settingsSectionDisplay => 'Affichage';

  @override
  String get settingsSectionConnection => 'Connexion';

  @override
  String get settingsSectionDataManagement => 'Gestion des données';

  @override
  String get settingsSectionSecurity => 'Sécurité';

  @override
  String get settingsSectionDangerZone => 'Zone de danger';

  @override
  String get settingsThemeLabel => 'Thème';

  @override
  String get settingsThemeSystem => 'Système';

  @override
  String get settingsThemeLight => 'Clair';

  @override
  String get settingsThemeDark => 'Sombre';

  @override
  String get settingsProxyHeadersLabel => 'En-têtes de proxy personnalisés';

  @override
  String get settingsPrivacyHideAmountsLabel => 'Masquer les montants';

  @override
  String get settingsPrivacyHideAmountsContent =>
      'Cacher les sommes d\'argent dans toute l\'application';

  @override
  String get settingsBiometricLabel => 'Verrouillage par empreinte';

  @override
  String get settingsBiometricEnable =>
      'Activer le verrouillage par empreinte ?';

  @override
  String get settingsBiometricEnableContent =>
      'Demander votre empreinte ou votre visage à chaque retour dans l\'application.';

  @override
  String get settingsCheckForUpdates => 'Rechercher une mise à jour';

  @override
  String get settingsUpdateAvailableTitle => 'Mise à jour disponible';

  @override
  String settingsUpdateAvailableContent(String version) {
    return 'La version $version est disponible. Mettre à jour maintenant ?';
  }

  @override
  String get settingsUpdateNewerVersionFallback => 'une version plus récente';

  @override
  String get settingsUpdateNow => 'Mettre à jour';

  @override
  String get settingsNoUpdateAvailable => 'Vous avez la dernière version.';

  @override
  String get settingsUpdateError => 'Impossible de rechercher une mise à jour.';

  @override
  String get settingsClearDataTitle => 'Effacer toutes les données';

  @override
  String get settingsClearDataContent =>
      'Les données gardées sur cet appareil seront effacées. Vos données sur le serveur ne seront pas touchées.';

  @override
  String get settingsClearData => 'Effacer les données';

  @override
  String get settingsClearDataSuccess => 'Données de l\'appareil effacées';

  @override
  String get settingsDeleteAccountTitle => 'Supprimer le compte';

  @override
  String get settingsDeleteAccount => 'Supprimer le compte';

  @override
  String get settingsSignOutTitle => 'Se déconnecter';

  @override
  String get settingsSignOutContent =>
      'Voulez-vous vraiment vous déconnecter ?';

  @override
  String get settingsSignOut => 'Se déconnecter';

  @override
  String get settingsDebugLogs => 'Journaux de diagnostic';

  @override
  String get ssoOnboardingTitle => 'Associer votre compte';

  @override
  String get ssoOnboardingTabLink => 'Compte existant';

  @override
  String get ssoOnboardingTabCreate => 'Nouveau compte';

  @override
  String get ssoOnboardingFirstNameLabel => 'Prénom';

  @override
  String get ssoOnboardingLastNameLabel => 'Nom';

  @override
  String get ssoOnboardingLinkButton => 'Associer le compte';

  @override
  String get ssoOnboardingCreateButton => 'Créer le compte';

  @override
  String get ssoOnboardingAcceptInvitation => 'Accepter l\'invitation';

  @override
  String get calendarTitle => 'Calendrier du compte';

  @override
  String get calendarAccountTypeSection => 'Type de compte';

  @override
  String get calendarSegmentAssets => 'Actifs';

  @override
  String get calendarSegmentLiabilities => 'Dettes';

  @override
  String get calendarSelectAccount => 'Choisir un compte';

  @override
  String get calendarMonthlyChange => 'Variation du mois';

  @override
  String get calendarNoTransactions => 'Aucune transaction ce jour-là';

  @override
  String get moreCalendar => 'Calendrier du compte';

  @override
  String get moreCalendarSubtitle =>
      'Voir l\'évolution du solde de chaque compte, mois par mois';

  @override
  String get moreRecentTransactions => 'Transactions récentes';

  @override
  String get moreRecentTransactionsSubtitle =>
      'Voir les dernières transactions de tous les comptes';

  @override
  String get biometricTitle => 'Application verrouillée';

  @override
  String get biometricSubtitle => 'Déverrouillez pour continuer';

  @override
  String get biometricUnlock => 'Déverrouiller';

  @override
  String get biometricAuthenticating => 'Vérification…';

  @override
  String get biometricLogOut => 'Se déconnecter';

  @override
  String get backendConfigTitle => 'Configuration';

  @override
  String get backendConfigSubtitle =>
      'Modifiez l\'adresse de votre serveur Sure';

  @override
  String get backendConfigExampleUrlsLabel => 'Exemples d\'adresses';

  @override
  String get backendConfigUrlLabel => 'Adresse du serveur Sure';

  @override
  String get backendConfigUrlHint => 'https://app.sure.am';

  @override
  String get backendConfigProxyHeadersLabel =>
      'En-têtes de proxy personnalisés';

  @override
  String get backendConfigProxyHeadersSubtitle =>
      'En-têtes facultatifs pour un proxy inverse ou une passerelle de connexion';

  @override
  String backendConfigProxyHeadersCount(int count) {
    return '$count configurés';
  }

  @override
  String get backendConfigTesting => 'Test en cours…';

  @override
  String get backendConfigTestButton => 'Tester la connexion';

  @override
  String get backendConfigContinueButton => 'Continuer';

  @override
  String get backendConfigChangeHint =>
      'Vous pourrez modifier cela plus tard dans les réglages.';

  @override
  String get recentTransactionsTitle => 'Transactions récentes';

  @override
  String get recentTransactionsEmpty => 'Aucune transaction';

  @override
  String get recentTransactionsDisplayLimit => 'Nombre affiché';

  @override
  String recentTransactionsShowN(int count) {
    return 'Afficher $count';
  }

  @override
  String get recentTransactionsPullToRefresh =>
      'Tirez vers le bas pour actualiser';

  @override
  String get logViewerTitle => 'Journaux de diagnostic';

  @override
  String get logViewerFilterAll => 'Tout';

  @override
  String get logViewerFilterInfo => 'Info';

  @override
  String get logViewerFilterWarning => 'Avertissement';

  @override
  String get logViewerFilterError => 'Erreur';

  @override
  String get logViewerFilterDebug => 'Débogage';

  @override
  String get logViewerAutoScrollEnable => 'Activer le défilement automatique';

  @override
  String get logViewerAutoScrollDisable =>
      'Désactiver le défilement automatique';

  @override
  String get logViewerCopyLogs => 'Copier les journaux';

  @override
  String get logViewerClearLogs => 'Effacer les journaux';

  @override
  String get logViewerLogsCopied => 'Journaux copiés dans le presse-papiers';

  @override
  String get logViewerEmpty => 'Aucun journal pour l\'instant';

  @override
  String get connectivityOffline => 'Vous êtes hors connexion';

  @override
  String connectivityPendingSync(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count transactions en attente de synchronisation',
      one: '$count transaction en attente de synchronisation',
    );
    return '$_temp0';
  }

  @override
  String get connectivitySyncNow => 'Synchroniser';

  @override
  String get proxyHeadersAddHeader => 'Ajouter un en-tête';

  @override
  String get proxyHeadersNameLabel => 'Nom de l\'en-tête';

  @override
  String get proxyHeadersNameHint => 'X-Auth-Token';

  @override
  String get proxyHeadersValueLabel => 'Valeur de l\'en-tête';

  @override
  String get proxyHeadersRemove => 'Retirer l\'en-tête';

  @override
  String get accountDetailRefreshTooltip => 'Actualiser le détail du compte';

  @override
  String get accountDetailRecentBalanceHistory => 'Évolution récente du solde';

  @override
  String get accountDetailTopHoldings => 'Principaux placements';

  @override
  String get accountDetailHoldingFallback => 'Placement';

  @override
  String accountDetailCashChip(String amount) {
    return 'Liquidités $amount';
  }

  @override
  String get biometricLockFailedRetry =>
      'La vérification a échoué. Touchez Déverrouiller pour réessayer.';

  @override
  String get settingsBiometricVerifyReason =>
      'Confirmez avec votre empreinte ou votre visage pour activer le verrouillage';

  @override
  String get settingsBiometricFailed =>
      'La vérification par empreinte ou visage a échoué.';

  @override
  String get settingsUpdateOpenStoreError =>
      'Impossible d\'ouvrir la page de la boutique d\'applications';

  @override
  String get settingsClearDataFailed =>
      'Impossible d\'effacer les données de l\'appareil.';

  @override
  String get settingsClearDataSuccessDetailed =>
      'Données de l\'appareil effacées. Tirez vers le bas pour les récupérer depuis le serveur.';

  @override
  String get settingsContactOpenLinkError => 'Impossible d\'ouvrir le lien';

  @override
  String get settingsResetAccountContent =>
      'La réinitialisation supprime tous vos comptes, catégories, marchands, étiquettes et autres données, mais conserve votre compte utilisateur.\n\nCette action est irréversible. Voulez-vous continuer ?';

  @override
  String get settingsResetAccount => 'Réinitialiser le compte';

  @override
  String get settingsResetAccountInitiated =>
      'La réinitialisation du compte a commencé. Cela peut prendre un moment.';

  @override
  String get settingsResetAccountFailed =>
      'Impossible de réinitialiser le compte';

  @override
  String get settingsDeleteAccountConfirmContent =>
      'La suppression de votre compte efface définitivement toutes vos données. Elle est irréversible.\n\nVoulez-vous vraiment supprimer votre compte ?';

  @override
  String get settingsDeleteAccountFailed => 'Impossible de supprimer le compte';

  @override
  String get settingsProxyHeadersNote =>
      'L\'application envoie ces en-têtes avec ses requêtes vers le serveur. Les pages de connexion ouvertes dans un navigateur externe peuvent ne pas les recevoir.';

  @override
  String get settingsProxyHeadersSaved =>
      'En-têtes de proxy personnalisés enregistrés';

  @override
  String get settingsProxyHeadersSaveFailed =>
      'Impossible d\'enregistrer les en-têtes de proxy personnalisés.';

  @override
  String settingsAppVersion(String version) {
    return 'Version de l\'application : $version';
  }

  @override
  String get settingsCheckForUpdatesSubtitle =>
      'Voir si une version plus récente est disponible';

  @override
  String get settingsContactUs => 'Nous contacter';

  @override
  String get settingsDebugLogsSemantics => 'Ouvrir les journaux de diagnostic';

  @override
  String get settingsDebugLogsSubtitle =>
      'Voir les journaux de diagnostic de l\'application';

  @override
  String get settingsGroupByAccountType => 'Regrouper par type de compte';

  @override
  String get settingsGroupByAccountTypeSubtitle =>
      'Regrouper les comptes par type (crypto, banque, etc.)';

  @override
  String get settingsProxyHeadersTileTitle => 'En-têtes de proxy personnalisés';

  @override
  String get settingsProxyHeadersTileSubtitleEmpty =>
      'En-têtes facultatifs pour un proxy inverse ou une passerelle de connexion';

  @override
  String settingsProxyHeadersTileSubtitleCount(int count) {
    return '$count configurés';
  }

  @override
  String get settingsClearDataTileSubtitle =>
      'Effacer les transactions et les comptes gardés sur cet appareil';

  @override
  String get settingsResetAccountTileSubtitle =>
      'Supprimer tous les comptes, catégories, marchands et étiquettes, en conservant votre compte utilisateur';

  @override
  String get settingsDeleteAccountTileSubtitle =>
      'Effacer définitivement toutes vos données. Cette action est irréversible.';

  @override
  String get settingsUserFallback => 'Utilisateur';

  @override
  String chatListDeleteMultiContent(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Supprimer $count conversations ? Cette action est irréversible.',
      one: 'Supprimer $count conversation ? Cette action est irréversible.',
    );
    return '$_temp0';
  }

  @override
  String get chatListDeletedSuccess => 'Conversations supprimées';

  @override
  String get chatListDeleteFailed =>
      'Impossible de supprimer les conversations';

  @override
  String get chatListIncomplete =>
      'Il peut manquer des conversations. Le chargement de la liste ne s\'est pas terminé.';

  @override
  String get chatListError => 'Impossible de charger les conversations';

  @override
  String get chatListJustNow => 'À l\'instant';

  @override
  String chatListDeleteSingleContent(String title) {
    return 'Voulez-vous vraiment supprimer « $title » ?';
  }

  @override
  String get loginSignUpOpenError =>
      'Impossible d\'ouvrir la page d\'inscription';

  @override
  String get loginApiKeyDialogTitle => 'Connexion par clé d\'API';

  @override
  String get loginApiKeyDialogBody =>
      'Saisissez votre clé d\'API pour vous connecter.';

  @override
  String get loginApiKeyInvalid => 'Clé d\'API non valide';

  @override
  String get loginApiKeySignIn => 'Se connecter';

  @override
  String get loginDemoOrSignUpPrefix => 'Compte de démonstration ou ';

  @override
  String get loginSignUpLink => 'inscription';

  @override
  String get loginSignUpSuffix => ' !';

  @override
  String get loginMfaInfo =>
      'La validation en deux étapes est activée. Saisissez votre code.';

  @override
  String get loginMfaCodeRequired => 'Saisissez votre code de vérification';

  @override
  String get loginOrDivider => 'ou';

  @override
  String get loginServerUrlHeading => 'Adresse du serveur Sure :';

  @override
  String get loginApiKeyLoginButton => 'Connexion par clé d\'API';

  @override
  String get loginBackendSettingsTooltip => 'Réglages du serveur';

  @override
  String get transactionEditSessionExpired =>
      'Session expirée. Reconnectez-vous.';

  @override
  String get transactionEditUpdated => 'Transaction mise à jour';

  @override
  String get transactionEditUpdateFailed =>
      'Impossible de mettre à jour la transaction';

  @override
  String transactionEditNameMaxLength(int max) {
    return 'Le nom ne doit pas dépasser $max caractères';
  }

  @override
  String get transactionEditNameInvalidChars =>
      'Le nom contient des caractères non acceptés';

  @override
  String transactionEditNotesMaxLength(int max) {
    return 'Les notes ne doivent pas dépasser $max caractères';
  }

  @override
  String get transactionEditNotesInvalidChars =>
      'Les notes contiennent des caractères non acceptés';

  @override
  String get transactionEditNoCategory => 'Aucune catégorie';

  @override
  String get transactionEditCurrentCategory => 'Catégorie actuelle';

  @override
  String get transactionEditNoMerchant => 'Aucun marchand';

  @override
  String get transactionEditCurrentMerchant => 'Marchand actuel';

  @override
  String get transactionEditNoTags => 'Aucune étiquette disponible';

  @override
  String get transactionEditUnknownTag => 'Étiquette inconnue';

  @override
  String get transactionEditSyncedOnly =>
      'Seules les transactions synchronisées peuvent être modifiées depuis le téléphone.';

  @override
  String get transactionEditCategoryHelper => 'Choisissez une autre catégorie';

  @override
  String get transactionEditMerchantHelper => 'Choisissez un autre marchand';

  @override
  String get transactionFormSessionExpired =>
      'Session expirée. Reconnectez-vous.';

  @override
  String get transactionFormAmountRequiredPrompt => 'Saisissez un montant';

  @override
  String get transactionFormAmountInvalidNumber => 'Saisissez un nombre valide';

  @override
  String get transactionFormAmountTooSmall =>
      'Le montant doit être supérieur à 0';

  @override
  String get transactionFormCreateSuccessOnline => 'Transaction créée';

  @override
  String get transactionFormCreateSuccessOffline =>
      'Transaction enregistrée (elle sera synchronisée au retour de la connexion)';

  @override
  String get transactionFormCreateFailed =>
      'Impossible de créer la transaction';

  @override
  String transactionFormGenericError(String error) {
    return 'Erreur : $error';
  }

  @override
  String get transactionFormLess => 'Moins';

  @override
  String get transactionFormMore => 'Plus';

  @override
  String get transactionFormDateHelper =>
      'Facultatif (par défaut : aujourd\'hui)';

  @override
  String get transactionFormNameHelper => 'Facultatif (par défaut : SureApp)';

  @override
  String get transactionFormCategoryLoading => 'Chargement des catégories…';

  @override
  String get transactionFormCategoryHelper => 'Facultatif';

  @override
  String get transactionFormNoCategory => 'Aucune catégorie';

  @override
  String get transactionFormCreateButton => 'Créer la transaction';

  @override
  String get transactionFormAmountHelper => 'Obligatoire';

  @override
  String get logViewerClearConfirm =>
      'Voulez-vous vraiment effacer tous les journaux ?';

  @override
  String get logViewerClear => 'Effacer';

  @override
  String get chatConversationEditTitle => 'Modifier le titre';

  @override
  String get chatConversationTitleLabel => 'Titre de la conversation';

  @override
  String get chatConversationRefreshTooltip => 'Actualiser';

  @override
  String get chatConversationLoadError =>
      'Impossible de charger la conversation';

  @override
  String get navEnableAiChatTitle => 'Activer l\'assistant IA ?';

  @override
  String get navEnableAiChatContent =>
      'L\'assistant IA est désactivé dans les réglages de votre compte. Voulez-vous l\'activer maintenant ?';

  @override
  String get navEnableAiChatNotNow => 'Pas maintenant';

  @override
  String get navEnableAiChatConfirm => 'Activer l\'IA';

  @override
  String get navEnableAiChatFailed =>
      'Impossible d\'activer l\'IA pour le moment.';

  @override
  String get transactionsListEditTooltip => 'Modifier la transaction';

  @override
  String get connectivitySignInToSync =>
      'Connectez-vous pour synchroniser les transactions';

  @override
  String get connectivitySyncSuccess => 'Transactions synchronisées';

  @override
  String get connectivitySyncFailed =>
      'Impossible de synchroniser les transactions. Réessayez.';

  @override
  String get connectivityAuthFailed => 'Connexion impossible. Réessayez.';

  @override
  String ssoOnboardingSignedInAs(String email) {
    return 'Connecté avec $email';
  }

  @override
  String get ssoOnboardingGoogleVerified => 'Compte Google vérifié';

  @override
  String get ssoOnboardingLinkCredentialsNote =>
      'Saisissez les identifiants de votre compte existant pour l\'associer à la connexion avec Google.';

  @override
  String get ssoOnboardingPendingInvitationNote =>
      'Une invitation vous attend. Acceptez-la pour rejoindre un foyer existant.';

  @override
  String get ssoOnboardingCreateIdentityNote =>
      'Créez un nouveau compte à partir de votre identité Google.';

  @override
  String get ssoOnboardingFirstNameRequired => 'Le prénom est obligatoire';

  @override
  String get ssoOnboardingLastNameRequired => 'Le nom est obligatoire';

  @override
  String get backendConfigTimeout =>
      'Le serveur ne répond pas. Vérifiez l\'adresse et réessayez.';

  @override
  String get backendConfigSuccess => 'Connexion réussie !';

  @override
  String backendConfigServerError(int code) {
    return 'Le serveur a répondu avec le code $code. Vérifiez qu\'il s\'agit bien d\'un serveur Sure.';
  }

  @override
  String backendConfigConnectionFailed(String error) {
    return 'Échec de la connexion : $error';
  }

  @override
  String backendConfigSaveFailed(String error) {
    return 'Impossible d\'enregistrer l\'adresse : $error';
  }

  @override
  String get backendConfigUrlRequired => 'Saisissez l\'adresse du serveur';

  @override
  String get backendConfigUrlScheme =>
      'L\'adresse doit commencer par http:// ou https://';

  @override
  String get backendConfigUrlInvalid => 'Saisissez une adresse valide';

  @override
  String get backendConfigHeadersHelp =>
      'L\'application envoie ces en-têtes avec ses requêtes vers le serveur. Les pages de connexion ouvertes dans un navigateur externe peuvent ne pas les recevoir.';

  @override
  String get recentTransactionsUnknownAccount => 'Compte inconnu';

  @override
  String get accountDetailUnavailable =>
      'Le détail du compte est momentanément indisponible';

  @override
  String chatListMinutesAgo(int minutes) {
    return 'il y a $minutes min';
  }

  @override
  String chatListHoursAgo(int hours) {
    return 'il y a $hours h';
  }

  @override
  String chatListDaysAgo(int days) {
    return 'il y a $days j';
  }

  @override
  String get chatConversationStartFailed =>
      'Impossible de démarrer la conversation. Réessayez.';

  @override
  String get moreBudgets => 'Budgets';

  @override
  String get moreBudgetsSubtitle => 'Dépenses prévues et réelles par catégorie';

  @override
  String get budgetsTitle => 'Budgets';

  @override
  String get budgetsPreviousMonth => 'Mois précédent';

  @override
  String get budgetsNextMonth => 'Mois suivant';

  @override
  String get budgetsBudgeted => 'Prévu';

  @override
  String get budgetsActual => 'Réel';

  @override
  String get budgetsRemaining => 'Reste';

  @override
  String get budgetsIncome => 'Revenus';

  @override
  String budgetsExpectedIncome(String amount) {
    return 'Attendus : $amount';
  }

  @override
  String budgetsOfAmount(String amount) {
    return 'sur $amount';
  }

  @override
  String budgetsAmountLeft(String amount) {
    return 'Reste $amount';
  }

  @override
  String budgetsOverBy(String amount) {
    return 'Dépassement de $amount';
  }

  @override
  String budgetsRolledOver(String amount) {
    return '+$amount reportés';
  }

  @override
  String get budgetsSharedBudget => 'Budget partagé';

  @override
  String get budgetsNoLimit => 'Sans budget';

  @override
  String get budgetsCategoriesTitle => 'Catégories';

  @override
  String budgetsFilterOverBudget(int count) {
    return 'Budget dépassé ($count)';
  }

  @override
  String get budgetsOverBudget => 'Budget dépassé';

  @override
  String get budgetsNearLimit => 'Proche de la limite';

  @override
  String budgetsBudgetNumber(int number) {
    return 'Budget $number';
  }

  @override
  String budgetsNoBudgetTitle(String month) {
    return 'Pas de budget pour $month';
  }

  @override
  String get budgetsNoBudgetMessage =>
      'Les budgets se créent dans Sure, sur le site. Ouvrez-y la page Budgets pour en préparer un pour ce mois.';

  @override
  String get budgetsNotSetUpMessage =>
      'Aucune limite de dépenses n\'est encore fixée pour ce mois. Fixez-les dans Sure, sur le site.';

  @override
  String get budgetsNoCategories =>
      'Aucune catégorie budgétée ni dépense ce mois-ci.';

  @override
  String get budgetsOfflineTitle => 'Vous êtes hors connexion';

  @override
  String get budgetsOfflineMessage =>
      'Connectez-vous à Internet pour charger le budget de ce mois.';

  @override
  String get budgetsOfflineCached =>
      'Hors connexion. Les chiffres affichés ont été chargés plus tôt.';

  @override
  String get budgetsRefreshFailed =>
      'Actualisation impossible. Les chiffres affichés ont été chargés plus tôt.';

  @override
  String get budgetsLoadFailed => 'Impossible de charger les budgets';

  @override
  String get budgetsSessionExpired =>
      'Votre session a expiré. Reconnectez-vous.';

  @override
  String budgetCategoryTransactionsEmpty(String month) {
    return 'Aucune transaction dans cette catégorie pour $month.';
  }

  @override
  String get budgetCategoryTransactionsLoadMore => 'Charger la suite';

  @override
  String get budgetCategoryTransactionsLoadFailed =>
      'Impossible de charger les transactions';

  @override
  String get moreCashFlow => 'Entrées et sorties';

  @override
  String get moreCashFlowSubtitle =>
      'Revenus, dépenses et épargne par catégorie';

  @override
  String get cashFlowTitle => 'Entrées et sorties';

  @override
  String get cashFlowPeriodCurrentMonth => 'Ce mois-ci';

  @override
  String get cashFlowPeriodLastMonth => 'Le mois dernier';

  @override
  String get cashFlowPeriodLast30Days => '30 derniers jours';

  @override
  String get cashFlowPeriodLast90Days => '90 derniers jours';

  @override
  String get cashFlowPeriodCurrentYear => 'Depuis le début de l\'année';

  @override
  String get cashFlowPeriodLast365Days => '365 derniers jours';

  @override
  String get cashFlowIncome => 'Revenus';

  @override
  String get cashFlowExpenses => 'Dépenses';

  @override
  String get cashFlowNetSavings => 'Épargne nette';

  @override
  String cashFlowSavingsRate(String rate) {
    return 'Taux d\'épargne : $rate';
  }

  @override
  String get cashFlowExpensesByCategory => 'Dépenses par catégorie';

  @override
  String get cashFlowIncomeByCategory => 'Revenus par catégorie';

  @override
  String cashFlowShareOfExpenses(String percent) {
    return '$percent des dépenses';
  }

  @override
  String cashFlowShareOfIncome(String percent) {
    return '$percent des revenus';
  }

  @override
  String get cashFlowEmpty => 'Aucun revenu ni dépense sur cette période';

  @override
  String get cashFlowEmptySubtitle =>
      'Essayez une autre période ou tirez vers le bas pour actualiser.';

  @override
  String get cashFlowNoExpenses => 'Aucune dépense sur cette période';

  @override
  String get cashFlowNoIncome => 'Aucun revenu sur cette période';

  @override
  String get cashFlowLoadFailed =>
      'Impossible de charger les entrées et sorties';

  @override
  String get cashFlowOffline =>
      'Vous êtes hors connexion. Les entrées et sorties sont calculées par votre serveur Sure : il faut donc une connexion.';

  @override
  String get cashFlowOutdated => 'Pas à jour';

  @override
  String get cashFlowTransactionsEmpty =>
      'Aucune transaction sur cette période';

  @override
  String get cashFlowTransactionsLoadFailed =>
      'Impossible de charger les transactions';

  @override
  String get splitBadge => 'Fractionnée';

  @override
  String get splitSectionTitle => 'Parts';

  @override
  String get splitSectionDescription =>
      'Cette transaction a été fractionnée en plusieurs parts, que voici.';

  @override
  String get splitChildTitle => 'Part d\'une transaction fractionnée';

  @override
  String get splitChildDescription =>
      'Cette ligne est une part d\'une transaction fractionnée. Pour la changer, modifiez les parts.';

  @override
  String get splitChildEditLocked =>
      'Une part ne se modifie pas directement. Utilisez « Modifier les parts » ci-dessous.';

  @override
  String get splitStatusUnknownLocked =>
      'Vérification en cours : cette transaction est-elle fractionnée ? Les champs restent verrouillés en attendant.';

  @override
  String get splitUncategorized => '(sans catégorie)';

  @override
  String get splitTransactionButton => 'Fractionner la transaction';

  @override
  String get splitTransactionDescription =>
      'Fractionnez cette transaction en plusieurs parts, chacune avec sa catégorie et son montant.';

  @override
  String get splitEditButton => 'Modifier les parts';

  @override
  String get splitUnsplitButton => 'Annuler le fractionnement';

  @override
  String get splitUnsplitTitle => 'Annuler le fractionnement';

  @override
  String get splitUnsplitConfirm =>
      'Toutes les parts seront supprimées et la transaction d\'origine sera rétablie.';

  @override
  String get splitUnsplitSuccess => 'Fractionnement annulé';

  @override
  String get splitUnsplitFailed => 'Impossible d\'annuler le fractionnement';

  @override
  String get splitOfflineNotice =>
      'Connectez-vous à Internet pour charger ou modifier les parts.';

  @override
  String get splitLoadFailed => 'Impossible de charger les parts.';

  @override
  String get splitEditorNewTitle => 'Fractionner la transaction';

  @override
  String get splitEditorEditTitle => 'Modifier les parts';

  @override
  String get splitEditorOriginalAmount => 'Montant d\'origine';

  @override
  String splitEditorRowLabel(int number) {
    return 'Part n° $number';
  }

  @override
  String get splitEditorNameLabel => 'Nom';

  @override
  String get splitEditorNamePlaceholder => 'Nom de la part';

  @override
  String get splitEditorNameRequired => 'Le nom est obligatoire';

  @override
  String get splitEditorAmountLabel => 'Montant';

  @override
  String get splitEditorAmountHelper =>
      'Saisissez les montants dans le même sens que la transaction d\'origine. Mettez un signe moins pour une part qui va dans l\'autre sens.';

  @override
  String get splitEditorAmountRequired => 'Le montant est obligatoire';

  @override
  String get splitEditorAmountInvalid => 'Saisissez un montant valide';

  @override
  String get splitEditorAmountZero => 'Le montant ne peut pas être nul';

  @override
  String splitEditorAmountTooPrecise(int decimals) {
    return 'Utilisez au plus $decimals chiffres après la virgule';
  }

  @override
  String get splitEditorCategoryLabel => 'Catégorie';

  @override
  String get splitEditorAddRow => 'Ajouter une part';

  @override
  String get splitEditorRemoveRow => 'Retirer la part';

  @override
  String get splitEditorRemaining => 'Reste à répartir';

  @override
  String get splitEditorAmountsMustMatch =>
      'Le total des parts doit être égal au montant de la transaction d\'origine.';

  @override
  String get splitEditorSubmitNew => 'Fractionner la transaction';

  @override
  String get splitEditorSubmitEdit => 'Mettre à jour les parts';

  @override
  String get splitEditorSaved => 'Transaction fractionnée';

  @override
  String get splitEditorUpdated => 'Parts mises à jour';

  @override
  String get splitEditorSaveFailed => 'Impossible d\'enregistrer les parts';

  @override
  String get splitEditorOffline =>
      'Vous êtes hors connexion. Les parts ne peuvent être enregistrées qu\'avec une connexion.';

  @override
  String get transactionsListSplitDeleteBlocked =>
      'Annulez le fractionnement de cette transaction avant de la supprimer.';

  @override
  String get transactionsListSplitStatusUnknown =>
      'Impossible de vérifier si cette transaction est fractionnée. Réessayez.';

  @override
  String get accountTypeDepository => 'Bank Account';

  @override
  String get accountTypeCreditCard => 'Credit Card';

  @override
  String get accountTypeInvestment => 'Investment';

  @override
  String get accountTypeLoan => 'Loan';

  @override
  String get accountTypeProperty => 'Property';

  @override
  String get accountTypeVehicle => 'Vehicle';

  @override
  String get accountTypeCrypto => 'Crypto';

  @override
  String get accountTypeOtherAsset => 'Other Asset';

  @override
  String get accountTypeOtherLiability => 'Other Liability';

  @override
  String get netWorthTitle => 'Net Worth';

  @override
  String get netWorthOutdated => 'Outdated';

  @override
  String get netWorthAssets => 'Assets';

  @override
  String get netWorthLiabilities => 'Liabilities';

  @override
  String get syncStatusPending => 'Pending';

  @override
  String get syncStatusPendingSemantics => 'Transaction pending sync';

  @override
  String get syncStatusDeleting => 'Deleting';

  @override
  String get syncStatusDeletingSemantics => 'Transaction pending deletion';

  @override
  String get syncStatusFailed => 'Failed';

  @override
  String get syncStatusFailedSemantics => 'Sync failed';

  @override
  String get receiptScanTitle => 'Scan receipt';

  @override
  String get receiptTakePhoto => 'Take photo';

  @override
  String get receiptChooseFromGallery => 'Choose from gallery';

  @override
  String receiptMaxPhotos(int count) {
    return 'Up to $count photos of one receipt. The first one is read; the others are attached to the transaction.';
  }

  @override
  String get receiptAccountLabel => 'Paid from';

  @override
  String get receiptNoAccounts =>
      'There are no accounts to add this receipt to yet.';

  @override
  String get receiptUpload => 'Upload receipt';

  @override
  String get receiptUploaded =>
      'Receipt uploaded. Its transaction will be filled in shortly.';

  @override
  String receiptScannerFailed(String message) {
    return 'Couldn\'t open the scanner: $message';
  }

  @override
  String receiptGalleryFailed(String message) {
    return 'Couldn\'t open your photos: $message';
  }

  @override
  String receiptUploadFailed(String message) {
    return 'Couldn\'t upload the receipt: $message';
  }

  @override
  String get receiptUploadTimedOut =>
      'The upload is taking too long and may still finish. Trying again now with the same photos and account is safe: the receipt won\'t be added twice. If you leave this screen, check the account before uploading the receipt again.';

  @override
  String get receiptUploadInterrupted =>
      'The upload was interrupted, so the receipt may or may not have arrived. Trying again now with the same photos and account is safe: the receipt won\'t be added twice. If you leave this screen, check the account before uploading the receipt again.';

  @override
  String get receiptRemovePhoto => 'Remove photo';

  @override
  String get addTransactionOption => 'Transaction';

  @override
  String get receiptProcessing => 'Processing receipt…';

  @override
  String get receiptNeedsReview => 'Needs review';

  @override
  String get receiptFailed => 'Couldn\'t read the receipt';

  @override
  String get receiptSectionTitle => 'Receipt';

  @override
  String get receiptReasonAccessLost =>
      'You can no longer add transactions to this account, so the receipt wasn\'t read.';

  @override
  String get receiptReasonAiUnavailable =>
      'None of the AI models set up could read this receipt. Fill in the transaction yourself.';

  @override
  String get receiptReasonCurrencyMismatch =>
      'The receipt is in a different currency than the account, so it was not matched to a bank transaction.';

  @override
  String get receiptReasonDuplicateReceipt =>
      'Another receipt on this account already records this payment.';

  @override
  String get receiptReasonFileDeleted =>
      'The receipt\'s file was deleted before it could be read.';

  @override
  String get receiptReasonFutureDate =>
      'The date read from the receipt is in the future.';

  @override
  String get receiptReasonIncompleteReading =>
      'Part of the receipt couldn\'t be read, for example a scanned page. Check the amounts.';

  @override
  String get receiptReasonInvalidNip =>
      'The tax ID read from the receipt is not valid.';

  @override
  String get receiptReasonItemsTotalMismatch =>
      'The receipt items don\'t add up to the total.';

  @override
  String get receiptReasonNegativeDiscount =>
      'A line on the receipt has a negative discount, so it wasn\'t split by category. Check the items.';

  @override
  String get receiptReasonMissingDate => 'The date could not be read.';

  @override
  String get receiptReasonMissingTotal => 'The total could not be read.';

  @override
  String get receiptReasonOldDate =>
      'The date read from the receipt is more than two years ago.';

  @override
  String get receiptReasonPossibleDuplicates =>
      'This receipt couldn\'t be matched to a bank transaction automatically, so it was added as a transaction of its own. If the bank already has this payment, check which transaction is the extra one before deleting it.';

  @override
  String get receiptReasonReadFailed =>
      'Something went wrong while the receipt was read. Upload it again, or fill in the transaction yourself.';

  @override
  String get receiptReasonSplitAfterBooking =>
      'Split this receipt by category once the bank has booked the payment.';

  @override
  String get receiptReasonSplitAfterReview =>
      'This receipt has items in several categories. Check what was read, then split it by category.';

  @override
  String get receiptReasonTooManyAttachments =>
      'The matching bank transaction already has too many attachments.';

  @override
  String get receiptReasonTransactionDeleted =>
      'The receipt\'s transaction was deleted before the receipt was read.';

  @override
  String get receiptReasonUnknownCurrency => 'The currency could not be read.';

  @override
  String get receiptReasonUnusableAnswer =>
      'The AI model couldn\'t make sense of this receipt. Fill in the transaction yourself.';

  @override
  String get receiptReasonVatTotalMismatch =>
      'The VAT summary doesn\'t add up to the total.';

  @override
  String get receiptReasonZeroTotal =>
      'The total read from the receipt is zero.';
}
