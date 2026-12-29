import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../providers/privacy_provider.dart';
import '../widgets/app_drawer.dart';
import '../widgets/lazy_indexed_stack.dart';
import 'budgets_screen.dart';
import 'calendar_screen.dart';
import 'cash_flow_screen.dart';
import 'chat_list_screen.dart';
import 'dashboard_screen.dart';
import 'intro_screen.dart';
import 'recent_transactions_screen.dart';
import 'settings_screen.dart';
import '../l10n/app_localizations.dart';

/// Pairs a drawer destination with the screen it displays. Every primary
/// destination lives in the shell's [LazyIndexedStack], so its [index] is the
/// slot that holds [screen].
class _PrimaryDestination {
  const _PrimaryDestination({required this.destination, required this.screen});

  final AppDrawerDestination destination;
  final Widget screen;
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen> {
  int _currentIndex = 0;
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _dashboardKey = GlobalKey<DashboardScreenState>();
  final _recentTransactionsKey = GlobalKey<RecentTransactionsScreenState>();
  final _calendarKey = GlobalKey<CalendarScreenState>();
  final _budgetsKey = GlobalKey<BudgetsScreenState>();
  final _cashFlowKey = GlobalKey<CashFlowScreenState>();

  // Refresh callbacks for resident destinations that need a nudge when shown
  // again, keyed by their slot index. Rebuilt each build because the indices
  // shift between the intro and dashboard layouts.
  final Map<int, VoidCallback> _activationHandlers = {};

  // Indices of previously visited destinations, most-recent last. The shell is
  // a single route hosting a stack, so switching destinations leaves no
  // Navigator history; this stack lets system back return to the destination
  // you came from instead of exiting the app. Entries are de-duplicated so back
  // walks distinct destinations in most-recently-visited order rather than
  // retracing every toggle.
  final List<int> _history = [];

  // The assistant screen sits at index 1 in both the intro and dashboard
  // layouts (see [_buildPrimaryDestinations]), so AI-gating keys off this.
  static const int _chatIndex = 1;

  // Owned here rather than in RecentTransactionsScreen so the filter can live
  // in the shell's single app bar as that destination's action.
  int _recentTransactionsLimit = 20;

  /// The shell's destinations, each paired with its screen. Order defines the
  /// `LazyIndexedStack` slot indices, so screens and destinations stay aligned
  /// by construction instead of via two parallel lists.
  List<_PrimaryDestination> _buildPrimaryDestinations(
    bool introLayout,
    AppLocalizations l,
    VoidCallback? onStartChat,
  ) {
    final primaries = <_PrimaryDestination>[];
    var index = 0;

    if (introLayout) {
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.auto_awesome_outlined,
          selectedIcon: Icons.auto_awesome,
          label: l.navIntro,
          index: index++,
        ),
        screen: IntroScreen(onStartChat: onStartChat),
      ));
    } else {
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.home_outlined,
          selectedIcon: Icons.home,
          label: l.navHome,
          index: index++,
          // The privacy toggle only masks values on the home dashboard.
          actions: [_buildPrivacyToggle()],
        ),
        screen: DashboardScreen(key: _dashboardKey),
      ));
    }

    // Assistant stays at index 1 in both layouts; [_chatIndex] relies on it.
    primaries.add(_PrimaryDestination(
      destination: AppDrawerDestination(
        icon: Icons.chat_bubble_outline,
        selectedIcon: Icons.chat_bubble,
        label: l.navAssistant,
        index: index++,
      ),
      screen: const ChatListScreen(),
    ));

    // Secondary features previously nested under a "More" screen and then
    // pushed as standalone routes. They are now primary destinations so the
    // drawer stays in reach everywhere; [LazyIndexedStack] keeps them from
    // being built until first opened.
    if (!introLayout) {
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.pie_chart_outline,
          selectedIcon: Icons.pie_chart,
          label: l.moreBudgets,
          index: index++,
        ),
        screen: BudgetsScreen(key: _budgetsKey),
      ));
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.calendar_month_outlined,
          selectedIcon: Icons.calendar_month,
          label: l.moreCalendar,
          index: index++,
        ),
        screen: CalendarScreen(key: _calendarKey),
      ));
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.insights_outlined,
          selectedIcon: Icons.insights,
          label: l.moreCashFlow,
          index: index++,
        ),
        screen: CashFlowScreen(key: _cashFlowKey),
      ));
      primaries.add(_PrimaryDestination(
        destination: AppDrawerDestination(
          icon: Icons.receipt_long_outlined,
          selectedIcon: Icons.receipt_long,
          label: l.moreRecentTransactions,
          index: index++,
          actions: [
            RecentTransactionsScreen.limitFilterAction(
              context: context,
              limit: _recentTransactionsLimit,
              onChanged: (value) =>
                  setState(() => _recentTransactionsLimit = value),
            ),
          ],
        ),
        screen: RecentTransactionsScreen(
          key: _recentTransactionsKey,
          limit: _recentTransactionsLimit,
        ),
      ));
    }

    primaries.add(_PrimaryDestination(
      destination: AppDrawerDestination(
        icon: Icons.settings_outlined,
        selectedIcon: Icons.settings,
        label: l.navSettings,
        index: index++,
      ),
      screen: const SettingsScreen(),
    ));

    return primaries;
  }

  Future<void> _handleDestinationSelected(
    int index,
    AuthProvider authProvider,
    bool introLayout,
  ) async {
    if (index == _chatIndex && !authProvider.aiEnabled) {
      final enabled = await _showEnableAiPrompt();
      if (!enabled) {
        return;
      }
    }

    if (mounted) {
      setState(() {
        if (index != _currentIndex) {
          // Record where we came from so back can return to it, keeping the
          // stack free of duplicates and in most-recently-visited order.
          _history
            ..remove(index)
            ..remove(_currentIndex)
            ..add(_currentIndex);
          _currentIndex = index;
        }
      });

      _onDestinationShown();
    }
  }

  void _handleSystemBack() {
    if (_history.isEmpty) {
      return;
    }
    setState(() {
      _currentIndex = _history.removeLast();
    });
    _onDestinationShown();
  }

  /// Nudges the destination now at [_currentIndex]. Screens in the shell's
  /// [LazyIndexedStack] stay resident, so they need a signal when shown again
  /// to reload data that may have gone stale while another destination was
  /// active. Handlers are registered per layout in [build].
  void _onDestinationShown() {
    _activationHandlers[_currentIndex]?.call();
  }

  Widget _buildPrivacyToggle() {
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Center(
        child: Tooltip(
          message: 'Toggle privacy',
          child: InkWell(
            onTap: () => context.read<PrivacyProvider>().toggle(),
            child: SizedBox(
              width: 36,
              height: 36,
              child: Icon(
                context.watch<PrivacyProvider>().hidden
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                semanticLabel: 'Toggle privacy',
              ),
            ),
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildTopBar(String title, {List<Widget>? actions}) {
    return AppBar(
      toolbarHeight: 60,
      elevation: 0,
      centerTitle: false,
      leading: Builder(
        builder: (context) {
          final l = AppLocalizations.of(context);
          return IconButton(
            icon: const Icon(Icons.menu),
            tooltip: l.drawerOpenLabel,
            onPressed: () => Scaffold.of(context).openDrawer(),
          );
        },
      ),
      title: Text(title),
      actions: actions,
    );
  }

  Future<bool> _showEnableAiPrompt() async {
    final l = AppLocalizations.of(context);
    final authProvider = Provider.of<AuthProvider>(context, listen: false);

    final shouldEnable = await showDialog<bool>(
      context: context,
      builder: (context) {
        final dl = AppLocalizations.of(context);
        return AlertDialog(
          title: Text(dl.navEnableAiChatTitle),
          content: Text(dl.navEnableAiChatContent),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(dl.navEnableAiChatNotNow),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(dl.navEnableAiChatConfirm),
            ),
          ],
        );
      },
    );

    if (shouldEnable != true) {
      return false;
    }

    final enabled = await authProvider.enableAi();

    if (!enabled && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(authProvider.errorMessage ?? l.navEnableAiChatFailed),
          backgroundColor: Colors.red,
        ),
      );
    }

    return enabled;
  }

  String _titleForIndex(List<AppDrawerDestination> destinations, int index) {
    for (final destination in destinations) {
      if (destination.index == index) {
        return destination.label;
      }
    }
    return destinations.isEmpty ? '' : destinations.first.label;
  }

  List<Widget>? _actionsForIndex(
    List<AppDrawerDestination> destinations,
    int index,
  ) {
    for (final destination in destinations) {
      if (destination.index == index) {
        return destination.actions;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Consumer<AuthProvider>(
      builder: (context, authProvider, _) {
        final introLayout = authProvider.isIntroLayout;
        final primaries = _buildPrimaryDestinations(
          introLayout,
          l,
          () => _handleDestinationSelected(_chatIndex, authProvider, introLayout),
        );
        final destinations = [for (final p in primaries) p.destination];
        final screens = [for (final p in primaries) p.screen];

        // Map each resident destination that needs an on-show refresh to its
        // slot, so the back/select handlers can reconcile its state. Rebuilt
        // here because indices shift between the intro and dashboard layouts.
        _activationHandlers.clear();
        for (final p in primaries) {
          final screen = p.screen;
          final i = p.destination.index;
          if (i == null) continue;
          if (screen is DashboardScreen) {
            _activationHandlers[i] =
                () => _dashboardKey.currentState?.reloadPreferences();
          } else if (screen is RecentTransactionsScreen) {
            _activationHandlers[i] =
                () => _recentTransactionsKey.currentState?.restoreUnfilteredScope();
          } else if (screen is CalendarScreen) {
            _activationHandlers[i] =
                () => _calendarKey.currentState?.refreshOnActivation();
          } else if (screen is BudgetsScreen) {
            _activationHandlers[i] =
                () => _budgetsKey.currentState?.refreshOnActivation();
          } else if (screen is CashFlowScreen) {
            _activationHandlers[i] =
                () => _cashFlowKey.currentState?.refreshOnActivation();
          }
        }

        if (_currentIndex >= screens.length) {
          _currentIndex = 0;
        }

        // Block the route-level pop while we have a destination to return to,
        // and handle it ourselves. `canPop: false` short-circuits the route's
        // pop before the open drawer's local-history entry can close it, so we
        // dismiss the drawer here first and only then walk destination history.
        return PopScope(
          canPop: _history.isEmpty,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) {
              return;
            }
            final scaffoldState = _scaffoldKey.currentState;
            if (scaffoldState != null && scaffoldState.isDrawerOpen) {
              scaffoldState.closeDrawer();
              return;
            }
            _handleSystemBack();
          },
          child: Scaffold(
            key: _scaffoldKey,
            appBar: _buildTopBar(
              _titleForIndex(destinations, _currentIndex),
              actions: _actionsForIndex(destinations, _currentIndex),
            ),
            drawer: AppDrawer(
              destinations: destinations,
              selectedIndex: _currentIndex,
              userName: authProvider.user?.displayName,
              onSelect: (index) =>
                  _handleDestinationSelected(index, authProvider, introLayout),
            ),
            body: LazyIndexedStack(
              index: _currentIndex,
              children: screens,
            ),
          ),
        );
      },
    );
  }
}
