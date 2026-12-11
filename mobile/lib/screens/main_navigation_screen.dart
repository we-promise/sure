import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/auth_provider.dart';
import '../providers/privacy_provider.dart';
import '../widgets/app_drawer.dart';
import 'budgets_screen.dart';
import 'calendar_screen.dart';
import 'cash_flow_screen.dart';
import 'chat_list_screen.dart';
import 'dashboard_screen.dart';
import 'intro_screen.dart';
import 'recent_transactions_screen.dart';
import 'settings_screen.dart';
import '../l10n/app_localizations.dart';

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen> {
  int _currentIndex = 0;
  final _dashboardKey = GlobalKey<DashboardScreenState>();

  // Indices of previously visited destinations, most-recent last. The shell is
  // a single route hosting an IndexedStack, so switching destinations leaves no
  // Navigator history; this stack lets system back return to the destination
  // you came from instead of exiting the app. Entries are de-duplicated so back
  // walks distinct destinations in most-recently-visited order rather than
  // retracing every toggle.
  final List<int> _history = [];

  // The assistant screen sits at index 1 in both the intro and dashboard
  // layouts (see [_buildScreens]), so AI-gating keys off this constant.
  static const int _chatIndex = 1;

  List<Widget> _buildScreens(bool introLayout, VoidCallback? onStartChat) {
    final screens = <Widget>[];

    if (!introLayout) {
      screens.add(DashboardScreen(key: _dashboardKey));
    }

    if (introLayout) {
      screens.add(IntroScreen(onStartChat: onStartChat));
    }

    screens.add(const ChatListScreen());

    screens.add(const SettingsScreen());

    return screens;
  }

  void _pushScreen(Widget screen) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => screen),
    );
  }

  /// Drawer destinations, kept in the same order and with the same conditional
  /// structure as [_buildScreens] so each destination's [index] lines up with
  /// its screen in the `IndexedStack`.
  List<AppDrawerDestination> _buildDestinations(
    bool introLayout,
    AppLocalizations l,
  ) {
    final destinations = <AppDrawerDestination>[];
    var index = 0;

    if (!introLayout) {
      destinations.add(AppDrawerDestination(
        icon: Icons.home_outlined,
        selectedIcon: Icons.home,
        label: l.navHome,
        index: index++,
      ));
    }

    if (introLayout) {
      destinations.add(AppDrawerDestination(
        icon: Icons.auto_awesome_outlined,
        selectedIcon: Icons.auto_awesome,
        label: l.navIntro,
        index: index++,
      ));
    }

    destinations.add(AppDrawerDestination(
      icon: Icons.chat_bubble_outline,
      selectedIcon: Icons.chat_bubble,
      label: l.navAssistant,
      index: index++,
    ));

    // Secondary features previously nested under a "More" screen. They push
    // routes rather than occupy an IndexedStack slot, so they stay lazy and
    // never show a selected state in the drawer.
    if (!introLayout) {
      destinations.add(AppDrawerDestination(
        icon: Icons.pie_chart_outline,
        selectedIcon: Icons.pie_chart_outline,
        label: l.moreBudgets,
        onTap: () => _pushScreen(const BudgetsScreen()),
      ));
      destinations.add(AppDrawerDestination(
        icon: Icons.calendar_month,
        selectedIcon: Icons.calendar_month,
        label: l.moreCalendar,
        onTap: () => _pushScreen(const CalendarScreen()),
      ));
      destinations.add(AppDrawerDestination(
        icon: Icons.insights,
        selectedIcon: Icons.insights,
        label: l.moreCashFlow,
        onTap: () => _pushScreen(const CashFlowScreen()),
      ));
      destinations.add(AppDrawerDestination(
        icon: Icons.receipt_long,
        selectedIcon: Icons.receipt_long,
        label: l.moreRecentTransactions,
        onTap: () => _pushScreen(const RecentTransactionsScreen()),
      ));
    }

    destinations.add(AppDrawerDestination(
      icon: Icons.settings_outlined,
      selectedIcon: Icons.settings,
      label: l.navSettings,
      index: index++,
    ));

    return destinations;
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

      if (!introLayout && index == 0) {
        _dashboardKey.currentState?.reloadPreferences();
      }
    }
  }

  void _handleSystemBack() {
    if (_history.isEmpty) {
      return;
    }
    setState(() {
      _currentIndex = _history.removeLast();
    });
    // Mirror the forward path's dashboard refresh. In the intro layout index 0
    // is the intro screen (no dashboard key attached), so this is a safe no-op.
    if (_currentIndex == 0) {
      _dashboardKey.currentState?.reloadPreferences();
    }
  }

  PreferredSizeWidget _buildTopBar(String title, {required bool showPrivacyToggle}) {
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
      actions: [
        // The privacy toggle only masks values on the home dashboard, so keep
        // it off the other destinations where it would do nothing.
        if (showPrivacyToggle)
          Padding(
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
          ),
      ],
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

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Consumer<AuthProvider>(
      builder: (context, authProvider, _) {
        final introLayout = authProvider.isIntroLayout;
        final screens = _buildScreens(
          introLayout,
          () => _handleDestinationSelected(_chatIndex, authProvider, introLayout),
        );
        final destinations = _buildDestinations(introLayout, l);

        if (_currentIndex >= screens.length) {
          _currentIndex = 0;
        }

        // Block the route-level pop while we have a destination to return to,
        // and handle it ourselves. When the drawer is open it owns a local
        // history entry that pops first, so this only fires with the drawer
        // closed.
        return PopScope(
          canPop: _history.isEmpty,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) {
              return;
            }
            _handleSystemBack();
          },
          child: Scaffold(
            appBar: _buildTopBar(
              _titleForIndex(destinations, _currentIndex),
              // Home is the dashboard at index 0 of the non-intro layout.
              showPrivacyToggle: !introLayout && _currentIndex == 0,
            ),
            drawer: AppDrawer(
              destinations: destinations,
              selectedIndex: _currentIndex,
              userName: authProvider.user?.displayName,
              onSelect: (index) =>
                  _handleDestinationSelected(index, authProvider, introLayout),
            ),
            body: IndexedStack(
              index: _currentIndex,
              children: screens,
            ),
          ),
        );
      },
    );
  }
}
