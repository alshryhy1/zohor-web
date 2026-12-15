import SwiftUI

enum LahzaFirstLook {
    static let storageKey = "lahza.firstLook.v1.seen"

    static var shouldPresent: Bool {
        !UserDefaults.standard.bool(forKey: storageKey)
    }

    static func markSeen() {
        UserDefaults.standard.set(true, forKey: storageKey)
    }
}

/// First-run sheet that surfaces the App Store 4.3 differentiators in the opening minute.
struct LahzaFirstLookSheet: View {
    var onPick: (AppTab) -> Void
    var onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture(perform: finish)

            VStack(alignment: .trailing, spacing: 18) {
                VStack(alignment: .trailing, spacing: 8) {
                    Text("لحظاتك")
                        .font(.system(.title2, design: .default, weight: .heavy))
                        .foregroundStyle(.white)
                    Text("مو تطبيق بث عام — ثلاث تجارب في مكان واحد")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)

                VStack(spacing: 10) {
                    featureRow(
                        title: "تحدي ١ ضد ١",
                        detail: "دعوة مذيع → قبول → سكور تحت LIVE",
                        symbol: "flag.2.crossed.fill",
                        tab: .live
                    )
                    featureRow(
                        title: "خريطة تنتهي خلال ساعات",
                        detail: "لقطات قريبة تختفي تلقائيًا — مو منشور دائم",
                        symbol: "map.fill",
                        tab: .map
                    )
                    featureRow(
                        title: "لحظات + بث + غرف صوت",
                        detail: "خلاصة لحظات، بث فيديو، وغرفة صوت من زر واحد",
                        symbol: "rectangle.stack.fill",
                        tab: .moments
                    )
                }

                Button(action: finish) {
                    Text("ابدأ الاستكشاف")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.black)
                .background(ZohorTheme.gold, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityLabel("ابدأ الاستكشاف")
            }
            .padding(22)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            }
            .padding(.horizontal, 22)
        }
        .accessibilityAddTraits(.isModal)
    }

    private func featureRow(title: String, detail: String, symbol: String, tab: AppTab) -> some View {
        Button {
            LahzaFirstLook.markSeen()
            onPick(tab)
            onDismiss()
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ZohorTheme.gold)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Text(detail)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(ZohorTheme.gold)
                    .frame(width: 28, height: 28)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    private func finish() {
        LahzaFirstLook.markSeen()
        onDismiss()
    }
}

struct LahzaLiveSignatureStrip: View {
    var onOpenChallengeHint: () -> Void
    var onOpenMap: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "تحدي ١ ضد ١", detail: "بعد بدء البث", action: onOpenChallengeHint)
                chip(title: "غرف صوت", detail: "من الزر بالأسفل", action: {})
                chip(title: "خريطة ساعات", detail: "لقطات تختفي", action: onOpenMap)
            }
            .padding(.horizontal, 20)
        }
        .accessibilityElement(children: .contain)
    }

    private func chip(title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ZohorTheme.ink)
                Text(detail)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ZohorTheme.inkMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.08), in: Capsule())
            .overlay {
                Capsule().strokeBorder(ZohorTheme.gold.opacity(0.35), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(detail)")
    }
}
