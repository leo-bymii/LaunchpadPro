import AppKit

enum AppBranding {
    static func icon(size: NSSize? = nil) -> NSImage? {
        let image: NSImage?
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "png") {
            image = NSImage(contentsOf: url)
        } else {
            image = NSImage(named: "AppIcon")
        }

        guard let image else { return nil }
        if let size {
            image.size = size
        }
        image.isTemplate = false
        return image
    }

    static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 19, height: 19)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let rocket = CGMutablePath()
            rocket.move(to: CGPoint(x: 16.5, y: 1.75))
            rocket.addQuadCurve(to: CGPoint(x: 17.25, y: 2.5), control: CGPoint(x: 17.3, y: 1.7))
            rocket.addQuadCurve(to: CGPoint(x: 12, y: 11.8), control: CGPoint(x: 16.8, y: 8.9))
            rocket.addLine(to: CGPoint(x: 12, y: 13))
            rocket.addQuadCurve(to: CGPoint(x: 7.75, y: 17.1), control: CGPoint(x: 10.7, y: 15.5))
            rocket.addQuadCurve(to: CGPoint(x: 7.1, y: 16.6), control: CGPoint(x: 6.9, y: 17.55))
            rocket.addLine(to: CGPoint(x: 7.75, y: 13.65))
            rocket.addLine(to: CGPoint(x: 6.5, y: 14))
            rocket.addLine(to: CGPoint(x: 5, y: 12.5))
            rocket.addLine(to: CGPoint(x: 5.35, y: 11.25))
            rocket.addLine(to: CGPoint(x: 2.4, y: 11.9))
            rocket.addQuadCurve(to: CGPoint(x: 1.9, y: 11.25), control: CGPoint(x: 1.45, y: 12.1))
            rocket.addQuadCurve(to: CGPoint(x: 6, y: 7), control: CGPoint(x: 3.5, y: 8.3))
            rocket.addLine(to: CGPoint(x: 7.2, y: 7))
            rocket.addQuadCurve(to: CGPoint(x: 16.5, y: 1.75), control: CGPoint(x: 10.1, y: 2.2))
            rocket.closeSubpath()
            rocket.addEllipse(in: CGRect(x: 10.9, y: 4.9, width: 3.2, height: 3.2))

            rocket.move(to: CGPoint(x: 2, y: 17))
            rocket.addQuadCurve(to: CGPoint(x: 4.3, y: 13.6), control: CGPoint(x: 2, y: 13.7))
            rocket.addQuadCurve(to: CGPoint(x: 5.4, y: 14.7), control: CGPoint(x: 5.3, y: 13.7))
            rocket.addQuadCurve(to: CGPoint(x: 2, y: 17), control: CGPoint(x: 5.3, y: 17))
            rocket.closeSubpath()

            context.setFillColor(NSColor.black.cgColor)
            context.addPath(rocket)
            context.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "LaunchpadPro"
        return image
    }
}
