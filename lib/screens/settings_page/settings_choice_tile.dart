import 'package:flutter/material.dart';

class SettingsChoiceTile extends StatelessWidget {
  const SettingsChoiceTile({
    super.key,
    required this.icon,
    required this.title,
    required this.control,
    this.description,
    this.controlWidth = 150,
  });

  final IconData icon;
  final String title;
  final String? description;
  final Widget control;
  final double controlWidth;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final stacked = constraints.maxWidth < 420 ||
              MediaQuery.textScalerOf(context).scale(16) > 20;
          final details = description == null ? null : Text(description!);
          return ListTile(
            leading: Icon(icon),
            title: Text(title),
            subtitle: stacked
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (details != null) details,
                      const SizedBox(height: 8),
                      control,
                      const SizedBox(height: 8),
                    ],
                  )
                : details,
            trailing:
                stacked ? null : SizedBox(width: controlWidth, child: control),
          );
        },
      );
}
