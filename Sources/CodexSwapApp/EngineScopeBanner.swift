import SwiftUI

/// Explains why a gateway-backed surface is inert and links to Gateway settings.
struct EngineScopeBanner: View {
    let model: EngineScopeBannerModel?
    let openGateway: () -> Void

    init(surface: EngineScopeSurface, embeddedGatewayEnabled: Bool, openGateway: @escaping () -> Void) {
        self.init(
            model: EngineScopePresentation.banner(for: surface, embeddedGatewayEnabled: embeddedGatewayEnabled),
            openGateway: openGateway
        )
    }

    init(model: EngineScopeBannerModel?, openGateway: @escaping () -> Void) {
        self.model = model
        self.openGateway = openGateway
    }

    var body: some View {
        if let model {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: model.systemImage)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(model.message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                if let action = model.action {
                    Button(action.title, action: openGateway)
                        .controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.3), lineWidth: 1))
            .accessibilityElement(children: .contain)
        }
    }
}

/// Colored icon with primary/secondary text, so status color never carries body-text contrast.
struct TintedStatusLabel: View {
    let text: String
    let systemImage: String
    let tint: Color
    var font: Font = .caption
    var emphasized = false

    init(_ text: String, systemImage: String, tint: Color, font: Font = .caption, emphasized: Bool = false) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
        self.font = font
        self.emphasized = emphasized
    }

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(emphasized ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
        }
        .font(font)
    }
}

/// Capsule badge with a colored dot and primary text.
struct StatusChip: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.primary)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
    }
}
