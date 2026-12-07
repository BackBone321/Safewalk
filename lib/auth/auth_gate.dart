import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import '../User/parent_dashboard.dart';
import '../admin/admin_dashboard.dart';
import '../login_dashboard/login_page.dart';

class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: FirebaseAuth.instance.authStateChanges(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const _AuthLoadingScreen();
        }

        final user = snapshot.data;
        if (user == null) {
          return const LoginPage();
        }

        return _RoleRouter(user: user);
      },
    );
  }
}

class _RoleRouter extends StatelessWidget {
  const _RoleRouter({required this.user});

  final User user;

  Future<({String role, bool active})> _resolveRole() async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();

      final data = doc.data() ?? <String, dynamic>{};
      final role = (data['role'] ?? '').toString().trim().toLowerCase();
      final status =
          (data['accountStatus'] ?? 'active').toString().trim().toLowerCase();
      final active = status != 'inactive' && status != 'disabled';
      if (role.isNotEmpty) return (role: role, active: active);
    } catch (_) {}

    final email = user.email?.trim().toLowerCase() ?? '';
    if (email == 'admin@gmail.com') return (role: 'admin', active: true);
    return (role: 'user', active: true);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<({String role, bool active})>(
      future: _resolveRole(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const _AuthLoadingScreen();
        }

        final result = snapshot.data;
        if (result != null && !result.active) {
          FirebaseAuth.instance.signOut();
          return const LoginPage();
        }

        final role = result?.role ?? 'user';
        switch (role) {
          case 'admin':
            return const AdminDashboardPage();
          case 'parent':
            return const ParentDashboardPage();
          case 'student':
          case 'user':
          default:
            // Parent-only system: unsupported roles are signed out to login.
            FirebaseAuth.instance.signOut();
            return const LoginPage();
        }
      },
    );
  }
}

class _AuthLoadingScreen extends StatelessWidget {
  const _AuthLoadingScreen();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}
