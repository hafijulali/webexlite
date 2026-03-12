import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/navigation/navigate.dart';
import 'package:packer/widgets/search_bar.dart';
import 'package:packer/widgets/snack_bar.dart';
import 'package:webexapis/webexapis.dart';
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
}) {
  final webexApis = context.watch<WebexApis?>();

  if (webexApis == null) {
    return AppBar(
      title: Text(hintText ?? ''),
      leading: IconButton(
        icon: const Icon(Icons.arrow_back_outlined),
        onPressed: () {
          safePop(context);
        },
      ),
    );
  }

  return AppBar(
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
    leading: IconButton(
      icon: const Icon(Icons.arrow_back_outlined),
      onPressed: () {
        safePop(context);
      },
    ),
    actions: actions(context, onRefresh: onRefresh),
  );
}

List<IconButton> actions(BuildContext context, {VoidCallback? onRefresh}) {
  return <IconButton>[
    IconButton(
      onPressed: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => const ProfilePage(),
          ),
        );
      },
      icon: const Icon(Icons.person_outline),
    ),
    IconButton(
      onPressed: onRefresh,
      icon: const Icon(Icons.refresh_outlined),
    ),
    IconButton(
      onPressed: () async =>
          safePushNamed(context, Constants().settingsPageRoute),
      icon: const Icon(Icons.settings_outlined),
    ),
  ];
}
