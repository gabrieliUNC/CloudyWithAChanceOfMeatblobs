import UIKit
import SwiftUI

@MainActor
enum Haptics {
    static let tap = UIImpactFeedbackGenerator(style: .light)
    static let notch = UIImpactFeedbackGenerator(style: .medium)
    static let selectStart = UIImpactFeedbackGenerator(style: .heavy)
    static let selectTick = UIImpactFeedbackGenerator(style: .rigid)

    static func prepareAll() {
        tap.prepare()
        notch.prepare()
        selectStart.prepare()
        selectTick.prepare()
    }
}

final class GridTransitionBridge {
    var frameLookup: ((String, Bool) -> (rect: CGRect, cornerRadius: CGFloat)?)?
    var imageLookup: ((String) -> UIImage?)?
    var hiddenIDHandler: ((String?) -> Void)?

    func frameInWindow(forItemID id: String, scrollIfNeeded: Bool) -> (rect: CGRect, cornerRadius: CGFloat)? {
        frameLookup?(id, scrollIfNeeded)
    }

    func currentImage(forItemID id: String) -> UIImage? {
        imageLookup?(id)
    }

    func setHiddenItemID(_ id: String?) {
        hiddenIDHandler?(id)
    }
}
