import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class DevicePicture extends StatelessWidget {
  const DevicePicture(this.name, {super.key, this.os = '', this.width = 76});

  final String name;
  final String os;
  final double width;

  static final _rules = rootBundle.loadString('assets/devices/rules.json').then(
    (source) {
      final rules = jsonDecode(source) as Map<String, dynamic>;
      return rules.map(
        (kind, pattern) =>
            MapEntry(kind, RegExp(pattern as String, caseSensitive: false)),
      );
    },
  );

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    height: width * .66,
    child: FutureBuilder(
      future: _rules,
      builder: (context, snapshot) {
        final kind =
            snapshot.data?.entries
                .firstWhere((entry) => entry.value.hasMatch('$name $os'))
                .key ??
            'unknown';
        return Image.asset(
          'assets/devices/$kind.png',
          excludeFromSemantics: true,
        );
      },
    ),
  );
}
