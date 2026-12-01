import SwiftUI
import UIKit

/// Clean, original SwiftUI slide-over sidebar drawer for iPhone conversations.
///
/// The drawer slides in from the leading edge over the active chat view with a dimming scrim.
/// Swiping right from the chat opens it when `enabled` is true; tapping the scrim or swiping left
/// closes it. Under Reduce Motion, the drawer cross-fades cleanly without horizontal translation.
struct ThreadsDrawer<Drawer: View>: ViewModifier {
    @Binding var isOpen: Bool
    var enabled: Bool
    @ViewBuilder var drawer: () -> Drawer

    @State private var dragOffset: CGFloat = 0
    @State private var isDragging = false
    @State private var containerWidth: CGFloat = 390
    @State private var horizontalScrollRects: [CGRect] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var drawerWidth: CGFloat {
        min(max(containerWidth * 0.80, 260), 360)
    }

    /// 0 = closed, 1 = fully open.
    private var openFraction: CGFloat {
        let base: CGFloat = isOpen ? 1 : 0
        guard isDragging, drawerWidth > 0 else { return base }
        return min(max(base + dragOffset / drawerWidth, 0), 1)
    }

    private var showDrawer: Bool {
        isOpen || isDragging || openFraction > 0.001
    }

    func body(content: Content) -> some View {
        ZStack(alignment: .leading) {
            content
                .environment(\.coveredByDrawer, isOpen)
                .accessibilityHidden(isOpen)
                .onPreferenceChange(SidewaysScrollAreas.self) { horizontalScrollRects = $0 }

            if showDrawer {
                scrim
                    .zIndex(1)

                drawerPanel
                    .zIndex(2)
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { containerWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in containerWidth = width }
            }
            .ignoresSafeArea()
        }
        .simultaneousGesture(swipeGesture, including: (enabled || isOpen) ? .all : .subviews)
        .sensoryFeedback(.impact(weight: .light), trigger: isOpen)
        .onChange(of: isOpen) { _, nowOpen in
            if nowOpen {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
    }

    private var scrim: some View {
        let maxOpacity: Double = colorScheme == .dark ? 0.45 : 0.25
        return Color.black.opacity(maxOpacity * Double(openFraction))
            .ignoresSafeArea()
            .contentShape(.rect)
            .onTapGesture {
                withAnimation(reduceMotion ? ThreadsDrawerMotion.fade : ThreadsDrawerMotion.settle) {
                    isOpen = false
                }
            }
            .allowsHitTesting(isOpen)
            .accessibilityElement()
            .accessibilityLabel(Text("Close Conversations"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                withAnimation(reduceMotion ? ThreadsDrawerMotion.fade : ThreadsDrawerMotion.settle) {
                    isOpen = false
                }
            }
            .accessibilityHidden(!isOpen)
    }

    private var drawerPanel: some View {
        drawer()
            .environment(\.inThreadsDrawer, true)
            .environment(\.drawerSliding, isDragging)
            .frame(width: drawerWidth)
            .frame(maxHeight: .infinity, alignment: .leading)
            .background(Tint.sidebar.ignoresSafeArea())
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Color(.separator).opacity(0.6))
                    .frame(width: 0.5)
                    .ignoresSafeArea()
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 14, x: 4)
            .offset(x: reduceMotion ? 0 : (openFraction - 1) * drawerWidth)
            .opacity(reduceMotion ? Double(openFraction) : 1)
            .allowsHitTesting(isOpen && !isDragging)
            .accessibilityHidden(!isOpen)
            .accessibilityAction(.escape) {
                withAnimation(reduceMotion ? ThreadsDrawerMotion.fade : ThreadsDrawerMotion.settle) {
                    isOpen = false
                }
            }
    }

    private func startsInHorizontalScroll(_ value: DragGesture.Value) -> Bool {
        !isOpen && value.startLocation.x > 28 && horizontalScrollRects.contains { $0.contains(value.startLocation) }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .global)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if !isDragging {
                    guard abs(dx) > abs(dy) * 1.4 else { return }
                    guard (isOpen && dx < 0) || (!isOpen && enabled && dx > 0) else { return }
                    guard !startsInHorizontalScroll(value) else { return }
                    isDragging = true
                }
                dragOffset = dx
            }
            .onEnded { value in
                guard isDragging else { return }
                let predictedEnd = openFraction + (value.predictedEndTranslation.width - value.translation.width) / max(drawerWidth, 1) * 0.35
                let shouldOpen = predictedEnd >= 0.5
                withAnimation(reduceMotion ? ThreadsDrawerMotion.fade : ThreadsDrawerMotion.settle) {
                    isOpen = shouldOpen
                    dragOffset = 0
                    isDragging = false
                }
            }
    }
}

enum ThreadsDrawerMotion {
    static let settle = Animation.snappy(duration: 0.32, extraBounce: 0.04)
    static let fade = Animation.easeInOut(duration: 0.20)
}

extension EnvironmentValues {
    /// True while the drawer is open over this page so ambient animations pause cleanly.
    @Entry var coveredByDrawer = false
    /// True inside the drawer list.
    @Entry var inThreadsDrawer = false
    /// True while a drag gesture is actively moving the drawer.
    @Entry var drawerSliding = false
}

/// Regions that consume horizontal swipes themselves (such as horizontally scrolling strips).
struct SidewaysScrollAreas: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func scrollsSideways(_ on: Bool = true) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: SidewaysScrollAreas.self, value: on ? [proxy.frame(in: .global)] : [])
            }
        }
    }

    func threadsDrawer<Drawer: View>(
        isOpen: Binding<Bool>,
        enabled: Bool,
        @ViewBuilder drawer: @escaping () -> Drawer
    ) -> some View {
        modifier(ThreadsDrawer(isOpen: isOpen, enabled: enabled, drawer: drawer))
    }
}
