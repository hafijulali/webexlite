import 'package:flutter/material.dart';
import 'package:packer/navigation/navigate.dart';
import 'package:packer/widgets/dot_menu.dart';
import 'package:packer/widgets/search_bar.dart';
import 'package:packer/widgets/snack_bar.dart';
import 'package:webexapis/routes/search/model.dart';

import '../../../init.dart';
import '../../core/constants/constants.dart';
import '../../screens/profile_page/profile_page.dart';

AppBar appBar(
  BuildContext context, {
  String? hintText,
  VoidCallback? onRefresh,
  TextEditingController? searchController,
  void Function()? onSearchEditingComplete,
  List<SearchResult>? searchResults,
  bool isSearchLoading = false,
  void Function(SearchResult)? onSearchResultTap,
  String? roomId,
  String? roomTitle,
  String? roomType,
}) {
  void navigateToProfile() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ProfilePage(
          roomId: roomId ?? currentRoomId,
          personEmail: null,
        ),
      ),
    );
  }

  return AppBar(
    leadingWidth: 80,
    title: Center(
      child: PackerSearchBar(
        searchTextController: searchController ?? searchTextController,
        hintText: hintText ?? Constants().currentPageRoute.substring(1),
        onSearch: (query) {
          if (onSearchEditingComplete != null) {
            onSearchEditingComplete();
          } else {
            showSnackbar(query);
          }
        },
        onResultTap: (dynamic result) => onSearchResultTap?.call(result),
        results: searchResults ?? [],
        isLoading: isSearchLoading,
        resultLabelBuilder: (result) {
          final data = result.data as Map<String, dynamic>?;
          final type = result.type?.toString() ?? '';

          if (type == 'person') {
            return data?['displayName'] ?? 'Unknown';
          } else if (type == 'room') {
            return data?['title'] ?? 'Untitled Room';
          } else if (type == 'message') {
            return data?['text'] ?? 'No message';
          }
          return data?['title'] ??
              data?['displayName'] ??
              data?['text'] ??
              'No title';
        },
      ),
    ),
    leading: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: const Icon(Icons.arrow_back_outlined),
          onPressed: () {
            safePop(context);
          },
        ),
      ],
    ),
    actions: [
      DotMenu(
        items: [
          DotMenuItem(
            icon: Icons.star_border,
            label: 'Favorites',
            onTap: () => safePushNamed(context, Constants().favoritesPageRoute),
          ),
          DotMenuItem(
            icon: Icons.person_outline,
            label: 'Profile',
            onTap: navigateToProfile,
          ),
          DotMenuItem(
            icon: Icons.refresh,
            label: 'Refresh',
            onTap: onRefresh ?? () {},
          ),
          DotMenuItem(
            icon: Icons.settings_outlined,
            label: 'Settings',
            onTap: () => safePushNamed(context, Constants().settingsPageRoute),
          ),
        ],
      ),
    ],
  );
}
