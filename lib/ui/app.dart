import 'package:flutter/material.dart';

import '../services/app_controller.dart';
import 'home_page.dart';

class NimServerApp extends StatelessWidget {
  const NimServerApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF76B900); // NVIDIA 绿
    final scheme = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'nim_server',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        scaffoldBackgroundColor: const Color(0xFF101318),
        cardColor: const Color(0xFF191D24),
        dividerColor: const Color(0xFF2A2F38),
        splashFactory: InkSparkle.splashFactory,
      ),
      home: HomePage(controller: controller),
    );
  }
}
