import 'package:flutter/material.dart';

import '../services/app_controller.dart';
import 'home_page.dart';
import 'theme.dart';

class NimServerApp extends StatelessWidget {
  const NimServerApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'nim_server',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.build(),
      home: HomePage(controller: controller),
    );
  }
}
