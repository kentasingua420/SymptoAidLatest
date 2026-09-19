import 'package:flutter/material.dart';
import '../utils/responsive.dart';

// ---------------------------------------------------------------------------
// High-Performance Custom Shimmer Effect (Native Flutter, 60fps)
// ---------------------------------------------------------------------------
class ShimmerLoading extends StatefulWidget {
  final Widget child;
  final bool isLoading;

  const ShimmerLoading({
    super.key,
    required this.child,
    this.isLoading = true,
  });

  @override
  State<ShimmerLoading> createState() => _ShimmerLoadingState();
}

class _ShimmerLoadingState extends State<ShimmerLoading>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isLoading) return widget.child;

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        return ShaderMask(
          blendMode: BlendMode.srcATop,
          shaderCallback: (bounds) {
            return LinearGradient(
              begin: const Alignment(-1.0, -0.3),
              end: const Alignment(1.0, 0.3),
              colors: const [
                Color(0xFFE2E8F0),
                Color(0xFFF8FAFC),
                Color(0xFFE2E8F0),
              ],
              stops: const [0.1, 0.5, 0.9],
              transform: _SlidingGradientTransform(slidePercent: _controller.value),
            ).createShader(bounds);
          },
          child: child,
        );
      },
      child: widget.child,
    );
  }
}

class _SlidingGradientTransform extends GradientTransform {
  final double slidePercent;
  const _SlidingGradientTransform({required this.slidePercent});

  @override
  Matrix4? transform(Rect bounds, {TextDirection? textDirection}) {
    return Matrix4.translationValues(bounds.width * (slidePercent * 2 - 1), 0.0, 0.0);
  }
}

// ---------------------------------------------------------------------------
// Skeleton Primitives
// ---------------------------------------------------------------------------
class SkeletonBox extends StatelessWidget {
  final double? width;
  final double height;
  final double borderRadius;
  final EdgeInsetsGeometry? margin;

  const SkeletonBox({
    super.key,
    this.width,
    required this.height,
    this.borderRadius = 10,
    this.margin,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        color: const Color(0xFFE2E8F0),
        borderRadius: BorderRadius.circular(borderRadius),
      ),
    );
  }
}

class SkeletonCircle extends StatelessWidget {
  final double size;
  final EdgeInsetsGeometry? margin;

  const SkeletonCircle({
    super.key,
    required this.size,
    this.margin,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      margin: margin,
      decoration: const BoxDecoration(
        color: Color(0xFFE2E8F0),
        shape: BoxShape.circle,
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 1. Health Track Skeleton
// ---------------------------------------------------------------------------
class HealthTrackSkeleton extends StatelessWidget {
  const HealthTrackSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ShimmerLoading(
      child: ResponsiveCenter(
        maxWidth: 720,
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 20,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // User greeting bar
              const SkeletonBox(width: 170, height: 26, borderRadius: 8),
              const SizedBox(height: 8),
              const SkeletonBox(width: 280, height: 14, borderRadius: 6),
              const SizedBox(height: 20),

              // Hero Status Card (large rounded card)
              const SkeletonBox(width: double.infinity, height: 145, borderRadius: 16),
              const SizedBox(height: 18),

              // Active Pill Tracker Card
              const SkeletonBox(width: double.infinity, height: 95, borderRadius: 14),
              const SizedBox(height: 18),

              // 7-Day Activity Tracker Card
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SkeletonBox(width: 140, height: 16, borderRadius: 6),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: List.generate(
                        7,
                        (_) => const Column(
                          children: [
                            SkeletonCircle(size: 32),
                            SizedBox(height: 6),
                            SkeletonBox(width: 20, height: 10, borderRadius: 4),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // Care Plan Section
              const SkeletonBox(width: 160, height: 18, borderRadius: 6),
              const SizedBox(height: 12),
              const SkeletonBox(width: double.infinity, height: 80, borderRadius: 12),
              const SizedBox(height: 10),
              const SkeletonBox(width: double.infinity, height: 80, borderRadius: 12),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 2. Medical History Skeleton
// ---------------------------------------------------------------------------
class MedicalHistorySkeleton extends StatelessWidget {
  const MedicalHistorySkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ShimmerLoading(
      child: ResponsiveCenter(
        maxWidth: 720,
        child: ListView(
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
          children: [
          // UX Legend Bar Placeholder
          const SkeletonBox(width: double.infinity, height: 46, borderRadius: 12),
          const SizedBox(height: 16),

          // 3-4 History Log Card Placeholders
          ...List.generate(
            4,
            (_) => Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Top row: date placeholder and tier badge placeholder
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      SkeletonBox(width: 110, height: 14, borderRadius: 6),
                      SkeletonBox(width: 75, height: 22, borderRadius: 12),
                    ],
                  ),
                  const SizedBox(height: 12),

                  // Condition title placeholder
                  const SkeletonBox(width: 190, height: 18, borderRadius: 6),
                  const SizedBox(height: 8),

                  // Confidence / score subtitle placeholder
                  const SkeletonBox(width: 130, height: 12, borderRadius: 5),
                  const SizedBox(height: 14),

                  // Symptoms tags row placeholder
                  Row(
                    children: const [
                      SkeletonBox(width: 65, height: 24, borderRadius: 12),
                      SizedBox(width: 8),
                      SkeletonBox(width: 80, height: 24, borderRadius: 12),
                      SizedBox(width: 8),
                      SkeletonBox(width: 55, height: 24, borderRadius: 12),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // View details button placeholder
                  const SkeletonBox(width: double.infinity, height: 38, borderRadius: 10),
                ],
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 3. Medical Profile Skeleton
// ---------------------------------------------------------------------------
class MedicalProfileSkeleton extends StatelessWidget {
  const MedicalProfileSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ShimmerLoading(
      child: ResponsiveCenter(
        maxWidth: 600,
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Title & subtitle
              const SkeletonBox(width: 220, height: 22, borderRadius: 6),
              const SizedBox(height: 16),

              // Top notice banner placeholder
              const SkeletonBox(width: double.infinity, height: 60, borderRadius: 12),
              const SizedBox(height: 24),

              // Metrics header
              const SkeletonBox(width: 140, height: 18, borderRadius: 6),
              const SizedBox(height: 14),

              // Row: Gender & Age
              const Row(
                children: [
                  Expanded(child: SkeletonBox(height: 52, borderRadius: 12)),
                  SizedBox(width: 14),
                  Expanded(child: SkeletonBox(height: 52, borderRadius: 12)),
                ],
              ),
              const SizedBox(height: 14),

              // Row: Height & Weight
              const Row(
                children: [
                  Expanded(child: SkeletonBox(height: 52, borderRadius: 12)),
                  SizedBox(width: 14),
                  Expanded(child: SkeletonBox(height: 52, borderRadius: 12)),
                ],
              ),
              const SizedBox(height: 14),

              // Calculated BMI placeholder
              const SkeletonBox(width: double.infinity, height: 52, borderRadius: 12),
              const SizedBox(height: 24),

              // Medical History section
              const SkeletonBox(width: 150, height: 18, borderRadius: 6),
              const SizedBox(height: 14),
              const SkeletonBox(width: double.infinity, height: 75, borderRadius: 12),
              const SizedBox(height: 14),
              const SkeletonBox(width: double.infinity, height: 75, borderRadius: 12),
              const SizedBox(height: 24),

              // Save button
              const SkeletonBox(width: double.infinity, height: 52, borderRadius: 12),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 4. Profile Skeleton
// ---------------------------------------------------------------------------
class ProfileSkeleton extends StatelessWidget {
  const ProfileSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return ShimmerLoading(
      child: ResponsiveCenter(
        maxWidth: 600,
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Title
              const SkeletonBox(width: 190, height: 22, borderRadius: 6),
              const SizedBox(height: 16),

              // Status notice
              const SkeletonBox(width: double.infinity, height: 60, borderRadius: 12),
              const SizedBox(height: 28),

              // Center avatar placeholder
              const Center(
                child: SkeletonCircle(size: 84),
              ),
              const SizedBox(height: 28),

              // Full Name input placeholder
              const SkeletonBox(width: 80, height: 14, borderRadius: 4),
              const SizedBox(height: 8),
              const SkeletonBox(width: double.infinity, height: 52, borderRadius: 12),
              const SizedBox(height: 20),

              // Email input placeholder
              const SkeletonBox(width: 60, height: 14, borderRadius: 4),
              const SizedBox(height: 8),
              const SkeletonBox(width: double.infinity, height: 52, borderRadius: 12),
              const SizedBox(height: 28),

              // Action cards (Change password / PIN)
              const SkeletonBox(width: double.infinity, height: 54, borderRadius: 12),
              const SizedBox(height: 12),
              const SkeletonBox(width: double.infinity, height: 54, borderRadius: 12),
              const SizedBox(height: 28),

              // Save button placeholder
              const SkeletonBox(width: double.infinity, height: 52, borderRadius: 12),
            ],
          ),
        ),
      ),
    );
  }
}
