import '../../core/theme/material_compat.dart';

import '../../core/constants/constants.dart';

List<Map<String, Icon>> navBarsItems() {
  return [
    {
      Constants().rooms: Icon(
        Icons.groups_outlined,
        color: Colors.redAccent,
      )
    },
    {
      Constants().calls: Icon(
        Icons.call_outlined,
        color: Colors.greenAccent,
      ),
    },
    {
      Constants().meetings: Icon(
        Icons.meeting_room_outlined,
        color: Colors.blueAccent,
      ),
    }
  ];
}
