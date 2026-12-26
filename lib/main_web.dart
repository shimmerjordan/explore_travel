import 'package:flutter/material.dart';

void initPlatform({required bool car}) {
  // No foreground task / background location on web.
}

Widget wrapWithForegroundTask({required Widget child}) => child;
