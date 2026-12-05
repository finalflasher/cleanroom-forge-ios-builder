import SwiftUI

extension View {
    func standardCardStyle() -> some View {
        self
            .padding()
            .background(Color.gray.opacity(0.2))
            .cornerRadius(12)
    }
}
