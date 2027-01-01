import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/screens/home_page/quick_switcher.dart';

void main() {
  test('includes matching spaces, people, and sections', () {
    final entries = quickSwitcherEntries([
      SearchResult(type: 'room', data: {'id': 'room-1', 'title': 'Atlas'}),
      SearchResult(type: 'person', data: {
        'id': 'person-1',
        'displayName': 'Morgan Lee',
      }),
      SearchResult(type: 'message', data: {'text': 'irrelevant'}),
    ], [
      const ChatSection('planning', 'Planning', []),
      const ChatSection('design', 'Design', []),
    ], query: 'an');

    expect(entries.map((entry) => entry.title), ['Morgan Lee', 'Planning']);
    expect(entries.map((entry) => entry.kind), [
      QuickSwitcherKind.person,
      QuickSwitcherKind.section,
    ]);
  });

  test('uses person name fields when display name is unavailable', () {
    final entries = quickSwitcherEntries([
      SearchResult(type: 'person', data: {
        'id': 'person-1',
        'firstName': 'Morgan',
        'lastName': 'Lee',
      }),
    ], const []);

    expect(entries.single.title, 'Morgan Lee');
  });
}
