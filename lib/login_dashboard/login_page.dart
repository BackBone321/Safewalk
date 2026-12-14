import 'dart:math';
import 'package:flutter/material.dart';
import '../auth/auth_service.dart';
import 'register.dart';
import 'forgot_password.dart';
import '../admin/admin_dashboard.dart';
import '../User/parent_dashboard.dart';
import '../theme/app_colors_bridge.dart';
import '../theme/app_theme.dart';
import '../main.dart' show themeController;

export '../theme/app_colors_bridge.dart' show AppColors;

// ─────────────────────────────────────────────
//  Particle model
// ─────────────────────────────────────────────
class _Particle {
  double x, y, speed, size, opacity;

  _Particle({
    required this.x,
    required this.y,
    required this.speed,
    required this.size,
    required this.opacity,
  });
}

// ─────────────────────────────────────────────
//  Login Page
// ─────────────────────────────────────────────
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> with TickerProviderStateMixin {
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final AuthService _authService = AuthService();

  bool _rememberMe = false;
  bool _obscurePass = true;
  bool _isLoading = false;

  late AnimationController _brandAnim;
  late AnimationController _cardAnim;
  late Animation<Offset> _brandSlide;
  late Animation<double> _brandFade;
  late Animation<Offset> _cardSlide;
  late Animation<double> _cardFade;
  late AnimationController _particleAnim;

  final List<_Particle> _particles = [];
  final Random _rng = Random();

  Future<void> _handleLogin() async {
    final loginInput = _emailCtrl.text.trim();
    final password = _passCtrl.text.trim();

    if (loginInput.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter your email/phone number and password.'),
        ),
      );
      return;
    }

    setState(() => _isLoading = true);

    try {
      final result = await _authService.signIn(
        loginInput: loginInput,
        password: password,
        location: 'Mobile App',
        deviceId: 'APP-LOGIN',
      );

      if (!mounted) return;

      if (!result.success) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(result.message)));
        return;
      }

      final role = result.role.toLowerCase().trim();

      if (role == 'admin') {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const AdminDashboardPage()),
        );
      } else if (role == 'parent') {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const ParentDashboardPage()),
        );
      } else if (role == 'student' || role == 'user') {
        // Parent-only system — unsupported roles stay on login.
        await _authService.signOut();
      } else {
        await _authService.signOut();
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Unknown role: $role')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_authService.getMessageFromError(e))),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  void initState() {
    super.initState();

    _brandAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 560),
    );
    _cardAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 680),
    );

    _brandSlide = Tween<Offset>(
      begin: const Offset(-0.08, 0),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _brandAnim, curve: Curves.easeOutCubic));

    _brandFade = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(CurvedAnimation(parent: _brandAnim, curve: Curves.easeOut));

    _cardSlide = Tween<Offset>(
      begin: const Offset(0.08, 0),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _cardAnim, curve: Curves.easeOutCubic));

    _cardFade = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(CurvedAnimation(parent: _cardAnim, curve: Curves.easeOut));

    _particleAnim =
        AnimationController(vsync: this, duration: const Duration(seconds: 1))
          ..addListener(_tickParticles)
          ..repeat();

    for (int i = 0; i < 10; i++) {
      _particles.add(
        _Particle(
          x: _rng.nextDouble(),
          y: _rng.nextDouble(),
          speed: 0.0003 + _rng.nextDouble() * 0.0006,
          size: 1.0 + _rng.nextDouble() * 2.0,
          opacity: 0.06 + _rng.nextDouble() * 0.12,
        ),
      );
    }

    _brandAnim.forward();
    _cardAnim.forward();
  }

  void _tickParticles() {
    for (final p in _particles) {
      p.y -= p.speed;
      if (p.y < -0.02) {
        p.y = 1.02;
        p.x = _rng.nextDouble();
      }
    }
  }

  @override
  void dispose() {
    _brandAnim.dispose();
    _cardAnim.dispose();
    _particleAnim.dispose();
    _emailCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  Widget _loginCard({required bool isCompact, required bool isPhone}) {
    return _LoginCard(
      slideAnim: _cardSlide,
      fadeAnim: _cardFade,
      emailCtrl: _emailCtrl,
      passCtrl: _passCtrl,
      rememberMe: _rememberMe,
      obscurePass: _obscurePass,
      isLoading: _isLoading,
      isCompact: isCompact,
      isPhone: isPhone,
      onRemember: (v) {
        setState(() => _rememberMe = v ?? false);
      },
      onTogglePass: () {
        setState(() => _obscurePass = !_obscurePass);
      },
      onLogin: _handleLogin,
      onRegister: () {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const RegisterPage()),
        );
      },
      onForgotPassword: () {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const ForgotPasswordPage()),
        );
      },
    );
  }

  void _openRegister() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const RegisterPage()),
    );
  }

  void _openForgotPassword() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ForgotPasswordPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final size = media.size;
    final viewInsets = media.viewInsets.bottom;
    final isPhone = size.width < 700;
    final isCompactLayout = size.width < 980;

    return AnimatedBuilder(
      animation: themeController,
      builder: (context, _) {
        AppColors.syncFromController(themeController);

        // Mobile: reference Sign In layout (wave + form), SafeWalk colors/fonts.
        if (isPhone) {
          return Scaffold(
            backgroundColor: AppColors.white,
            resizeToAvoidBottomInset: true,
            body: _MobileSignInShell(
              emailCtrl: _emailCtrl,
              passCtrl: _passCtrl,
              rememberMe: _rememberMe,
              obscurePass: _obscurePass,
              isLoading: _isLoading,
              viewInsets: viewInsets,
              fadeAnim: _cardFade,
              slideAnim: _cardSlide,
              onRemember: (v) => setState(() => _rememberMe = v ?? false),
              onTogglePass: () => setState(() => _obscurePass = !_obscurePass),
              onLogin: _handleLogin,
              onRegister: _openRegister,
              onForgotPassword: _openForgotPassword,
            ),
          );
        }

        return Scaffold(
          backgroundColor: AppColors.offWhite,
          resizeToAvoidBottomInset: true,
          body: Stack(
            children: [
              Container(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: Alignment(-0.45, -0.75),
                    radius: 1.7,
                    colors: [Color(0xFFEDF7F1), AppColors.offWhite],
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  height: 4,
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        AppColors.green,
                        AppColors.bright,
                        AppColors.gold,
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 8,
                right: 8,
                child: SafeArea(
                  child: ThemeToggleButton(controller: themeController),
                ),
              ),
              RepaintBoundary(
                child: CustomPaint(
                  size: size,
                  isComplex: false,
                  willChange: true,
                  painter: _ParticlePainter(
                    particles: _particles,
                    repaint: _particleAnim,
                  ),
                ),
              ),
              const _CornerDecorations(compact: false),
              SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: EdgeInsets.fromLTRB(
                      isCompactLayout ? 14 : 24,
                      isCompactLayout ? 20 : 32,
                      isCompactLayout ? 14 : 24,
                      (isCompactLayout ? 20 : 32) + viewInsets,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: isCompactLayout ? 640 : 1140,
                      ),
                      child: isCompactLayout
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                FadeTransition(
                                  opacity: _brandFade,
                                  child: SlideTransition(
                                    position: _brandSlide,
                                    child: _BrandPanel(isCompact: true),
                                  ),
                                ),
                                const SizedBox(height: 18),
                                _loginCard(isCompact: true, isPhone: false),
                              ],
                            )
                          : Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: FadeTransition(
                                    opacity: _brandFade,
                                    child: SlideTransition(
                                      position: _brandSlide,
                                      child: _BrandPanel(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 34),
                                _VerticalSeparator(),
                                const SizedBox(width: 34),
                                _loginCard(isCompact: false, isPhone: false),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ─────────────────────────────────────────────
//  Mobile Sign In (reference layout × SafeWalk brand)
// ─────────────────────────────────────────────
class _MobileSignInShell extends StatelessWidget {
  final TextEditingController emailCtrl;
  final TextEditingController passCtrl;
  final bool rememberMe;
  final bool obscurePass;
  final bool isLoading;
  final double viewInsets;
  final Animation<double> fadeAnim;
  final Animation<Offset> slideAnim;
  final ValueChanged<bool?> onRemember;
  final VoidCallback onTogglePass;
  final VoidCallback onLogin;
  final VoidCallback onRegister;
  final VoidCallback onForgotPassword;

  const _MobileSignInShell({
    required this.emailCtrl,
    required this.passCtrl,
    required this.rememberMe,
    required this.obscurePass,
    required this.isLoading,
    required this.viewInsets,
    required this.fadeAnim,
    required this.slideAnim,
    required this.onRemember,
    required this.onTogglePass,
    required this.onLogin,
    required this.onRegister,
    required this.onForgotPassword,
  });

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: fadeAnim,
      child: SlideTransition(
        position: slideAnim,
        child: Column(
          children: [
            // Green crest with wave into white form (matches reference).
            ClipPath(
              clipper: _SignInWaveClipper(),
              child: Container(
                width: double.infinity,
                color: AppColors.green,
                padding: EdgeInsets.only(
                  top: MediaQuery.of(context).padding.top + 12,
                  left: 22,
                  right: 22,
                  bottom: 56,
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: AppColors.greenMid,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: AppColors.gold,
                              width: 1.2,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            'SW',
                            style: TextStyle(
                              fontFamily: 'CormorantGaramond',
                              fontSize: 16,
                              fontWeight: FontWeight.w400,
                              color: AppColors.gold,
                            ),
                          ),
                        ),
                        const Spacer(),
                        ThemeToggleButton(controller: themeController),
                      ],
                    ),
                    const SizedBox(height: 28),
                    Text(
                      'Sign In',
                      style: TextStyle(
                        fontFamily: 'CormorantGaramond',
                        fontSize: 48,
                        fontWeight: FontWeight.w600,
                        height: 1,
                        color: AppColors.white,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'To our Safewalk',
                      style: TextStyle(
                        fontFamily: 'JosefinSans',
                        fontSize: 11,
                        letterSpacing: 1.4,
                        color: AppColors.goldLt,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ColoredBox(
                color: AppColors.white,
                child: SingleChildScrollView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: EdgeInsets.fromLTRB(24, 8, 24, 28 + viewInsets),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _MobileSignInField(
                        label: 'Email',
                        hint: 'Enter your email',
                        controller: emailCtrl,
                        keyboardType: TextInputType.emailAddress,
                        textInputAction: TextInputAction.next,
                      ),
                      const SizedBox(height: 18),
                      _MobileSignInField(
                        label: 'Password',
                        hint: '••••••••••••',
                        controller: passCtrl,
                        obscure: obscurePass,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => onLogin(),
                        suffixIcon: IconButton(
                          onPressed: onTogglePass,
                          icon: Icon(
                            obscurePass
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            color: AppColors.green.withOpacity(0.45),
                            size: 20,
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: Checkbox(
                              value: rememberMe,
                              onChanged: onRemember,
                              activeColor: AppColors.green,
                              checkColor: AppColors.goldLt,
                              side: BorderSide(
                                color: AppColors.green.withOpacity(0.35),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            'Remember me',
                            style: TextStyle(
                              fontFamily: 'JosefinSans',
                              fontSize: 12,
                              color: AppColors.green.withOpacity(0.75),
                            ),
                          ),
                          const Spacer(),
                          GestureDetector(
                            onTap: onForgotPassword,
                            child: Text(
                              'Forgot password?',
                              style: TextStyle(
                                fontFamily: 'JosefinSans',
                                fontSize: 12,
                                color: AppColors.green,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 28),
                      _MobileSignInButton(isLoading: isLoading, onTap: onLogin),
                      const SizedBox(height: 28),
                      Center(
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              'New here?  ',
                              style: TextStyle(
                                fontFamily: 'JosefinSans',
                                fontSize: 13,
                                color: AppColors.green.withOpacity(0.55),
                              ),
                            ),
                            GestureDetector(
                              onTap: onRegister,
                              child: Text(
                                'Create an account',
                                style: TextStyle(
                                  fontFamily: 'JosefinSans',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.goldDark,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SignInWaveClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) {
    final path = Path()
      ..lineTo(0, size.height - 36)
      ..cubicTo(
        size.width * 0.22,
        size.height - 8,
        size.width * 0.42,
        size.height - 58,
        size.width * 0.62,
        size.height - 28,
      )
      ..cubicTo(
        size.width * 0.78,
        size.height - 6,
        size.width * 0.90,
        size.height - 34,
        size.width,
        size.height - 22,
      )
      ..lineTo(size.width, 0)
      ..close();
    return path;
  }

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}

class _MobileSignInField extends StatelessWidget {
  final String label;
  final String hint;
  final TextEditingController controller;
  final TextInputType keyboardType;
  final TextInputAction textInputAction;
  final bool obscure;
  final Widget? suffixIcon;
  final ValueChanged<String>? onSubmitted;

  const _MobileSignInField({
    required this.label,
    required this.hint,
    required this.controller,
    this.keyboardType = TextInputType.text,
    this.textInputAction = TextInputAction.next,
    this.obscure = false,
    this.suffixIcon,
    this.onSubmitted,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontFamily: 'JosefinSans',
            fontSize: 12,
            color: AppColors.green.withOpacity(0.78),
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(
            color: AppColors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.border),
          ),
          child: TextField(
            controller: controller,
            keyboardType: keyboardType,
            textInputAction: textInputAction,
            obscureText: obscure,
            onSubmitted: onSubmitted,
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 15,
              color: AppColors.green,
              fontWeight: FontWeight.w400,
            ),
            cursorColor: AppColors.goldDark,
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: TextStyle(
                fontFamily: 'JosefinSans',
                fontSize: 14,
                color: AppColors.green.withOpacity(0.35),
              ),
              suffixIcon: suffixIcon,
              border: InputBorder.none,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 16,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MobileSignInButton extends StatelessWidget {
  final bool isLoading;
  final VoidCallback onTap;

  const _MobileSignInButton({required this.isLoading, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: isLoading ? null : onTap,
        borderRadius: BorderRadius.circular(18),
        child: Ink(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: const LinearGradient(
              colors: [AppColors.gold, AppColors.bright, AppColors.greenMid],
            ),
            boxShadow: [
              BoxShadow(
                color: AppColors.green.withOpacity(0.18),
                blurRadius: 18,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: isLoading
              ? Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.white,
                    ),
                  ),
                )
              : Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: AppColors.white.withOpacity(0.2),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        Icons.login_rounded,
                        size: 16,
                        color: AppColors.white,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      'Sign In',
                      style: TextStyle(
                        fontFamily: 'JosefinSans',
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                        color: AppColors.white,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Brand Panel
// ─────────────────────────────────────────────
class _BrandPanel extends StatelessWidget {
  final bool isCompact;
  final bool isPhone;

  _BrandPanel({this.isCompact = false, this.isPhone = false});

  Widget _logoMark({required double size, required double fontSize}) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.green,
        border: Border.all(color: AppColors.gold, width: 1.4),
        boxShadow: [
          BoxShadow(
            color: AppColors.green.withOpacity(0.18),
            blurRadius: 22,
            spreadRadius: 2,
          ),
        ],
      ),
      child: Center(
        child: Text(
          'SW',
          style: TextStyle(
            fontFamily: 'CormorantGaramond',
            fontSize: fontSize,
            fontWeight: FontWeight.w300,
            color: AppColors.gold,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Phone: same brand language in a compact horizontal header so the form fits.
    if (isPhone) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
        decoration: BoxDecoration(
          color: AppColors.white.withOpacity(0.88),
          border: Border.all(color: AppColors.border),
          boxShadow: [
            BoxShadow(
              color: AppColors.shadow,
              blurRadius: 24,
              offset: Offset(0, 10),
            ),
          ],
        ),
        child: Row(
          children: [
            _logoMark(size: 54, fontSize: 18),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      style: TextStyle(
                        fontFamily: 'CormorantGaramond',
                        fontSize: 28,
                        fontWeight: FontWeight.w300,
                        height: 1.05,
                        color: AppColors.green,
                      ),
                      children: const [
                        TextSpan(text: 'Safe'),
                        TextSpan(
                          text: 'Walk',
                          style: TextStyle(
                            fontStyle: FontStyle.italic,
                            color: AppColors.goldDark,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'SECURE ACCESS PORTAL',
                    style: TextStyle(
                      fontSize: 8,
                      letterSpacing: 2.4,
                      color: AppColors.green.withOpacity(0.8),
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      constraints: BoxConstraints(maxWidth: isCompact ? 640 : 420),
      padding: EdgeInsets.all(isCompact ? 24 : 34),
      decoration: BoxDecoration(
        color: AppColors.white.withOpacity(0.88),
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: AppColors.shadow,
            blurRadius: 30,
            offset: Offset(0, 12),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _logoMark(size: isCompact ? 62 : 76, fontSize: isCompact ? 20 : 24),
          SizedBox(height: isCompact ? 18 : 24),
          RichText(
            text: TextSpan(
              style: TextStyle(
                fontFamily: 'CormorantGaramond',
                fontSize: isCompact ? 44 : 54,
                fontWeight: FontWeight.w300,
                height: 1.03,
                color: AppColors.green,
              ),
              children: [
                TextSpan(text: 'Safe\n'),
                TextSpan(
                  text: 'Walk',
                  style: TextStyle(
                    fontStyle: FontStyle.italic,
                    color: AppColors.goldDark,
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: isCompact ? 8 : 10),
          Text(
            'SECURE ACCESS PORTAL',
            style: TextStyle(
              fontSize: isCompact ? 8 : 9,
              letterSpacing: isCompact ? 3.2 : 6,
              color: AppColors.green.withOpacity(0.8),
              fontWeight: FontWeight.w400,
            ),
          ),
          SizedBox(height: isCompact ? 22 : 30),
          Container(
            width: 56,
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [AppColors.gold, Colors.transparent],
              ),
            ),
          ),
          SizedBox(height: isCompact ? 18 : 28),
          Text(
            'LOGIN AS ADMIN, STUDENT,\nOR PARENT/GUARDIAN USING\nYOUR REGISTERED ACCOUNT.',
            style: TextStyle(
              fontSize: isCompact ? 10 : 11,
              letterSpacing: isCompact ? 1.2 : 2,
              height: isCompact ? 1.65 : 2,
              color: AppColors.textSub,
              fontWeight: FontWeight.w300,
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Vertical Separator
// ─────────────────────────────────────────────
class _VerticalSeparator extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 320,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, AppColors.border, Colors.transparent],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Login Card
// ─────────────────────────────────────────────
class _LoginCard extends StatelessWidget {
  final Animation<Offset> slideAnim;
  final Animation<double> fadeAnim;
  final TextEditingController emailCtrl;
  final TextEditingController passCtrl;
  final bool rememberMe;
  final bool obscurePass;
  final bool isLoading;
  final bool isCompact;
  final bool isPhone;
  final ValueChanged<bool?> onRemember;
  final VoidCallback onTogglePass;
  final VoidCallback onLogin;
  final VoidCallback onRegister;
  final VoidCallback onForgotPassword;

  _LoginCard({
    required this.slideAnim,
    required this.fadeAnim,
    required this.emailCtrl,
    required this.passCtrl,
    required this.rememberMe,
    required this.obscurePass,
    required this.isLoading,
    required this.isCompact,
    this.isPhone = false,
    required this.onRemember,
    required this.onTogglePass,
    required this.onLogin,
    required this.onRegister,
    required this.onForgotPassword,
  });

  @override
  Widget build(BuildContext context) {
    final cardPad = isPhone ? 22.0 : (isCompact ? 26.0 : 52.0);
    return FadeTransition(
      opacity: fadeAnim,
      child: SlideTransition(
        position: slideAnim,
        child: Container(
          width: isCompact ? double.infinity : 400,
          decoration: BoxDecoration(
            color: AppColors.white,
            border: Border.all(color: AppColors.border, width: 1),
            borderRadius: BorderRadius.circular(2),
            boxShadow: [
              BoxShadow(
                color: AppColors.shadow,
                blurRadius: 40,
                spreadRadius: 0,
                offset: Offset(0, 12),
              ),
            ],
          ),
          child: Stack(
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  height: 1,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Colors.transparent,
                        AppColors.gold,
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.all(cardPad),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'SECURE ACCESS',
                      style: TextStyle(
                        fontSize: 9,
                        letterSpacing: isPhone ? 2.8 : (isCompact ? 3.2 : 5),
                        color: AppColors.gold.withOpacity(0.9),
                        fontWeight: FontWeight.w300,
                      ),
                    ),
                    SizedBox(height: isCompact ? 8 : 10),
                    Text.rich(
                      TextSpan(
                        style: TextStyle(
                          fontFamily: 'CormorantGaramond',
                          fontSize: isPhone ? 28 : (isCompact ? 30 : 34),
                          fontWeight: FontWeight.w300,
                          height: 1.1,
                          color: AppColors.green,
                        ),
                        children: const [
                          TextSpan(text: 'Welcome\n'),
                          TextSpan(
                            text: 'back',
                            style: TextStyle(
                              fontStyle: FontStyle.italic,
                              color: AppColors.goldDark,
                            ),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(height: isPhone ? 20 : (isCompact ? 24 : 36)),
                    _LuxuryField(
                      label: 'EMAIL',
                      hint: 'Enter your email',
                      controller: emailCtrl,
                      keyboardType: TextInputType.emailAddress,
                      textInputAction: TextInputAction.next,
                    ),
                    SizedBox(height: isPhone ? 16 : (isCompact ? 18 : 28)),
                    _LuxuryField(
                      label: 'PASSWORD',
                      hint: '••••••••••••',
                      controller: passCtrl,
                      obscure: obscurePass,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => onLogin(),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscurePass
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                          color: AppColors.green.withOpacity(0.4),
                          size: 18,
                        ),
                        onPressed: onTogglePass,
                      ),
                    ),
                    SizedBox(height: isPhone ? 14 : (isCompact ? 16 : 28)),
                    if (isCompact) ...[
                      Row(
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: Checkbox(
                              value: rememberMe,
                              onChanged: onRemember,
                              activeColor: AppColors.green,
                              checkColor: AppColors.gold,
                              side: BorderSide(
                                color: AppColors.border,
                                width: 1,
                              ),
                            ),
                          ),
                          SizedBox(width: 10),
                          Text(
                            'REMEMBER ME',
                            style: TextStyle(
                              fontSize: 9,
                              letterSpacing: 2,
                              color: AppColors.textSub,
                              fontWeight: FontWeight.w300,
                            ),
                          ),
                        ],
                      ),
                      SizedBox(height: 12),
                      GestureDetector(
                        onTap: onForgotPassword,
                        child: Text(
                          'FORGOT PASSWORD?',
                          style: TextStyle(
                            fontSize: 9,
                            letterSpacing: 2,
                            color: AppColors.textSub,
                            fontWeight: FontWeight.w300,
                          ),
                        ),
                      ),
                    ] else
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              SizedBox(
                                width: 18,
                                height: 18,
                                child: Checkbox(
                                  value: rememberMe,
                                  onChanged: onRemember,
                                  activeColor: AppColors.green,
                                  checkColor: AppColors.gold,
                                  side: BorderSide(
                                    color: AppColors.border,
                                    width: 1,
                                  ),
                                ),
                              ),
                              SizedBox(width: 10),
                              Text(
                                'REMEMBER ME',
                                style: TextStyle(
                                  fontSize: 9,
                                  letterSpacing: 3,
                                  color: AppColors.textSub,
                                  fontWeight: FontWeight.w300,
                                ),
                              ),
                            ],
                          ),
                          GestureDetector(
                            onTap: onForgotPassword,
                            child: Text(
                              'FORGOT PASSWORD?',
                              style: TextStyle(
                                fontSize: 9,
                                letterSpacing: 3,
                                color: AppColors.textSub,
                                fontWeight: FontWeight.w300,
                              ),
                            ),
                          ),
                        ],
                      ),
                    SizedBox(height: isCompact ? 22 : 32),
                    _SignInButton(onTap: onLogin, isLoading: isLoading),
                    SizedBox(height: isCompact ? 16 : 24),
                    Center(
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 6,
                        runSpacing: 2,
                        children: [
                          Text(
                            'NEW HERE?',
                            style: TextStyle(
                              fontSize: 9,
                              letterSpacing: isCompact ? 2 : 3,
                              color: AppColors.textSub,
                              fontWeight: FontWeight.w300,
                            ),
                          ),
                          GestureDetector(
                            onTap: onRegister,
                            child: Text(
                              'CREATE AN ACCOUNT',
                              style: TextStyle(
                                fontSize: 9,
                                letterSpacing: isCompact ? 2 : 3,
                                color: AppColors.green,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Luxury Input Field
// ─────────────────────────────────────────────
class _LuxuryField extends StatefulWidget {
  final String label;
  final String hint;
  final TextEditingController controller;
  final TextInputType keyboardType;
  final TextInputAction textInputAction;
  final ValueChanged<String>? onSubmitted;
  final bool obscure;
  final Widget? suffixIcon;

  const _LuxuryField({
    required this.label,
    required this.hint,
    required this.controller,
    this.keyboardType = TextInputType.text,
    this.textInputAction = TextInputAction.next,
    this.onSubmitted,
    this.obscure = false,
    this.suffixIcon,
  });

  @override
  State<_LuxuryField> createState() => _LuxuryFieldState();
}

class _LuxuryFieldState extends State<_LuxuryField>
    with SingleTickerProviderStateMixin {
  late AnimationController _lineAnim;
  late Animation<double> _lineWidth;

  @override
  void initState() {
    super.initState();
    _lineAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _lineWidth = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(CurvedAnimation(parent: _lineAnim, curve: Curves.easeOutCubic));
  }

  @override
  void dispose() {
    _lineAnim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      onFocusChange: (hasFocus) {
        if (hasFocus) {
          _lineAnim.forward();
        } else {
          _lineAnim.reverse();
        }
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.label,
            style: TextStyle(
              fontSize: 9,
              letterSpacing: 4,
              color: AppColors.gold.withOpacity(0.9),
              fontWeight: FontWeight.w300,
            ),
          ),
          SizedBox(height: 10),
          Stack(
            children: [
              Container(
                decoration: BoxDecoration(
                  color: AppColors.offWhite,
                  borderRadius: BorderRadius.circular(2),
                  border: Border.all(
                    color: AppColors.border.withOpacity(0.5),
                    width: 1,
                  ),
                ),
                child: TextField(
                  controller: widget.controller,
                  keyboardType: widget.keyboardType,
                  textInputAction: widget.textInputAction,
                  onSubmitted: widget.onSubmitted,
                  obscureText: widget.obscure,
                  style: TextStyle(
                    fontSize: 14,
                    letterSpacing: 2,
                    color: AppColors.textMain,
                    fontWeight: FontWeight.w300,
                  ),
                  cursorColor: AppColors.gold,
                  decoration: InputDecoration(
                    hintText: widget.hint,
                    hintStyle: TextStyle(
                      color: AppColors.textSub.withOpacity(0.5),
                      fontSize: 14,
                      letterSpacing: 2,
                    ),
                    suffixIcon: widget.suffixIcon,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 14,
                    ),
                    isDense: true,
                  ),
                ),
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: AnimatedBuilder(
                  animation: _lineWidth,
                  builder: (_, __) => Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: _lineWidth.value,
                      child: Container(height: 1.2, color: AppColors.gold),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Sign In Button
// ─────────────────────────────────────────────
class _SignInButton extends StatelessWidget {
  final VoidCallback onTap;
  final bool isLoading;

  const _SignInButton({required this.onTap, required this.isLoading});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: Material(
        color: AppColors.green,
        child: InkWell(
          onTap: isLoading ? null : onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 16),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border.all(color: AppColors.gold.withOpacity(0.65)),
            ),
            child: isLoading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.gold,
                    ),
                  )
                : Text(
                    'LOGIN',
                    style: TextStyle(
                      color: AppColors.white,
                      letterSpacing: 4,
                      fontSize: 11,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────
//  Background particles painter
// ─────────────────────────────────────────────
class _ParticlePainter extends CustomPainter {
  final List<_Particle> particles;

  _ParticlePainter({required this.particles, required Listenable repaint})
    : super(repaint: repaint);

  @override
  void paint(Canvas canvas, Size size) {
    for (final p in particles) {
      final paint = Paint()
        ..color = AppColors.gold.withOpacity(p.opacity)
        ..style = PaintingStyle.fill;

      canvas.drawCircle(
        Offset(p.x * size.width, p.y * size.height),
        p.size,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ParticlePainter oldDelegate) => false;
}

// ─────────────────────────────────────────────
//  Corner decorations
// ─────────────────────────────────────────────
class _CornerDecorations extends StatelessWidget {
  final bool compact;

  const _CornerDecorations({this.compact = false});

  @override
  Widget build(BuildContext context) {
    final inset = compact ? 12.0 : 20.0;
    return IgnorePointer(
      child: Stack(
        children: [
          Positioned(
            top: inset,
            left: inset,
            child: _CornerPiece(size: compact ? 28 : 42),
          ),
          Positioned(
            top: inset,
            right: inset,
            child: _CornerPiece(isRight: true, size: compact ? 28 : 42),
          ),
          Positioned(
            bottom: inset,
            left: inset,
            child: _CornerPiece(isBottom: true, size: compact ? 28 : 42),
          ),
          Positioned(
            bottom: inset,
            right: inset,
            child: _CornerPiece(
              isRight: true,
              isBottom: true,
              size: compact ? 28 : 42,
            ),
          ),
        ],
      ),
    );
  }
}

class _CornerPiece extends StatelessWidget {
  final bool isRight;
  final bool isBottom;
  final double size;

  const _CornerPiece({
    this.isRight = false,
    this.isBottom = false,
    this.size = 42,
  });

  @override
  Widget build(BuildContext context) {
    return Transform(
      alignment: Alignment.center,
      transform: Matrix4.rotationZ(
        isRight && isBottom
            ? pi
            : isRight
            ? pi / 2
            : isBottom
            ? -pi / 2
            : 0,
      ),
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(painter: _CornerPainter()),
      ),
    );
  }
}

class _CornerPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppColors.gold.withOpacity(0.55)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..moveTo(0, size.height)
      ..lineTo(0, 0)
      ..lineTo(size.width, 0);

    canvas.drawPath(path, paint);

    canvas.drawLine(const Offset(10, 0), const Offset(10, 10), paint);
    canvas.drawLine(const Offset(0, 10), const Offset(10, 10), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
