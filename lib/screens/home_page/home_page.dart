import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/widgets/nav_bar.dart';
import 'package:packer/widgets/snack_bar.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/constants/constants.dart';
import '../../custom/widgets/app_bar.dart';
import '../../custom/widgets/nav_bar.dart';
import '../../init.dart';
import '../meetings_page/bloc/meetings_bloc.dart';
import '../meetings_page/bloc/meetings_event.dart';
import '../meetings_page/meetings_page.dart';

import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import '../rooms_page/bloc/rooms_bloc.dart';
import '../rooms_page/bloc/rooms_event.dart';
import '../rooms_page/rooms_page.dart';
import '../search_page/bloc/search_bloc.dart';
import '../search_page/bloc/search_event.dart';
import '../search_page/bloc/search_state.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final PageController pageController;
  final TextEditingController _searchController = TextEditingController();
  Map<int, GlobalKey<NavigatorState>> navigatorKey =
      <int, GlobalKey<NavigatorState>>{
    0: GlobalKey<NavigatorState>(),
    1: GlobalKey<NavigatorState>(),
    2: GlobalKey<NavigatorState>(),
  };

  @override
  void initState() {
    super.initState();
    pageController = PageController(initialPage: currentPageIndex);
    logger?.debug("initState", source: 'HomePage');
    if (accessToken == null || accessToken!.isEmpty) {
      PackerSnackBar(content: Constants().apiKeyNotSet).show();
    } else {}
  }

  @override
  void dispose() {
    logger?.debug("dispose", source: 'HomePage');
    pageController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onItemTapped(int gotoIndex) {
    setState(() {
      currentPageIndex = gotoIndex;
      currentPath = routes.keys.toList().elementAt(currentPageIndex);
      pageController.jumpToPage(currentPageIndex);
    });
    logger?.debug("bottom nav tapped, index: $gotoIndex $currentPath",
        source: 'HomePage');
  }

  void _onRefresh(BuildContext refreshContext) {
    logger?.debug("refreshing page $currentPageIndex", source: 'HomePage');
    switch (currentPageIndex) {
      case 0:
        logger?.debug("refreshing rooms", source: 'HomePage');
        refreshContext
            .read<RoomsBloc>()
            .add(const LoadRooms(forceRefresh: true));
        break;
      case 1:
        logger?.debug("skipping refresh for messages page", source: 'HomePage');
        break;
      case 2:
        logger?.debug("refreshing meetings", source: 'HomePage');
        refreshContext
            .read<MeetingsBloc>()
            .add(const LoadMeetings(forceRefresh: true));
        break;
    }
    logger?.debug("refresh complete", source: 'HomePage');
  }

  @override
  Widget build(BuildContext context) {
    logger?.debug("Building", source: 'HomePage');
    final webexApis = context.read<WebexApis?>();
    logger?.debug("webexApis is null: ${webexApis == null}",
        source: 'HomePage');

    final tabs = [
      Builder(
        builder: (context) => RoomsPage(),
      ),
      Builder(
        builder: (context) =>
            const MessagesPage(roomId: '', roomTitle: '', roomType: ''),
      ),
      Builder(
        builder: (context) =>
            MeetingsPage(onGoToFirstPage: () => pageController.jumpToPage(0)),
      ),
    ];

    return BlocBuilder<SearchBloc, SearchState>(
      builder: (context, searchState) {
        List<SearchResult> searchResults = [];
        bool isSearchLoading = false;

        if (searchState is SearchLoaded) {
          searchResults = searchState.results;
        } else if (searchState is SearchLoading) {
          isSearchLoading = true;
        }

        return Scaffold(
          appBar: appBar(context,
              onRefresh: () => _onRefresh(context),
              searchController: _searchController,
              searchResults: searchResults,
              isSearchLoading: isSearchLoading,
              onSearchEditingComplete: () {
                logger?.debug("onSearchEditingComplete triggered",
                    source: 'HomePage');
                final query = _searchController.text;
                if (query.isNotEmpty) {
                  context.read<SearchBloc>().add(PerformSearch(query));
                }
              },
              onSearchResultTap: (result) {
                logger?.debug("Search result tapped: ${result.data}",
                    source: 'HomePage');
                final data = result.data as Map<String, dynamic>;
                final resultType = result.type?.toString() ?? '';
                String? roomId;
                String roomTitle = 'Chat';
                String roomType = '';

                if (resultType == 'room') {
                  roomId = data['id'] as String?;
                  roomTitle = data['title'] as String? ?? 'Chat';
                  roomType = data['type'] as String? ?? '';
                } else if (resultType == 'person') {
                  final personId = data['id'] as String?;
                  final emailsList = data['emails'] as List?;
                  final personEmail = emailsList?.isNotEmpty == true
                      ? emailsList!.first.toString()
                      : null;
                  logger?.debug(
                      "Looking for person - id: $personId, email: $personEmail",
                      source: 'HomePage');

                  if (personId != null || personEmail != null) {
                    final cachedRooms = roomsDatabase?.get('rooms') as List?;
                    logger?.debug(
                        "Cached rooms count: ${cachedRooms?.length ?? 0}",
                        source: 'HomePage');

                    if (cachedRooms != null) {
                      for (final roomData in cachedRooms) {
                        final roomMap = Map<String, dynamic>.from(roomData);
                        logger?.debug(
                            "Room: ${roomMap['id']} - type: ${roomMap['type']}",
                            source: 'HomePage');

                        if (roomMap['type'] == 'direct') {
                          final participants = roomMap['participants'] as List?;
                          final person = roomMap['personId'] as String?;
                          final personEmailCached =
                              roomMap['personEmail'] as String?;

                          logger?.debug(
                              "Direct room ${roomMap['id']} - personId: $person, personEmail: $personEmailCached",
                              source: 'HomePage');

                          if (personId != null && person == personId) {
                            roomId = roomMap['id'] as String?;
                            roomTitle = roomMap['title'] as String? ?? 'Chat';
                            roomType = 'direct';
                            break;
                          } else if (personEmail != null &&
                              personEmailCached == personEmail) {
                            roomId = roomMap['id'] as String?;
                            roomTitle = roomMap['title'] as String? ?? 'Chat';
                            roomType = 'direct';
                            break;
                          }

                          if (participants != null) {
                            for (final p in participants) {
                              final pMap = Map<String, dynamic>.from(p);
                              if ((personId != null &&
                                      pMap['id'] == personId) ||
                                  (personEmail != null &&
                                      pMap['email'] == personEmail)) {
                                roomId = roomMap['id'] as String?;
                                roomTitle =
                                    roomMap['title'] as String? ?? 'Chat';
                                roomType = 'direct';
                                break;
                              }
                            }
                          }
                        }
                        if (roomId != null) break;
                      }
                    }
                  }
                }

                if (roomId != null) {
                  final webexApis = context.read<WebexApis>();
                  final currentRoomId = roomId;
                  Constants().currentPageRoute =
                      "${Constants().messagesPageRoute} $roomTitle";
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => RepositoryProvider.value(
                        value: webexApis,
                        child: BlocProvider(
                          create: (context) =>
                              MessagesBloc(webexApis: webexApis),
                          child: MessagesPage(
                            roomTitle: roomTitle,
                            roomId: currentRoomId,
                            roomType: roomType,
                          ),
                        ),
                      ),
                    ),
                  );
                }
              }),
          body: PageView(
            controller: pageController,
            children: tabs,
            onPageChanged: (value) {
              logger?.debug("page changed to $value", source: 'HomePage');
              setState(() {
                currentPageIndex = value;
                currentPath = routes.keys.toList().elementAt(currentPageIndex);
              });
            },
          ),
          bottomNavigationBar: PackerNavBar(
            items: navBarsItems(),
            currentIndex: currentPageIndex,
            onItemTapped: _onItemTapped,
          ),
        );
      },
    );
  }

  Navigator navigateTo() => Navigator(
        key: navigatorKey[currentPageIndex],
        onGenerateRoute: (RouteSettings settings) => MaterialPageRoute(
          builder: routes.values.toList().elementAt(currentPageIndex),
        ),
      );
}
