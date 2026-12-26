import SwiftUI
import DashUIKit

struct BlockExplorerSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    var onExplorerSelected: (BlockExplorer) -> Void
    
    var body: some View {
        VStack(spacing: 0) {
            Text(String(localized: "Select block explorer",
                comment: "Transaction details › block explorer list: title of the sheet where the user picks a website to view the transaction."))
                .font(.calloutMedium)
                .foregroundColor(.dash.primaryText)
                .padding(.vertical, 16)
            
            VStack(spacing: 2) {
                ForEach(BlockExplorer.allCases) { explorer in
                    Button(action: {
                        onExplorerSelected(explorer)
                        dismiss()
                    }) {
                        HStack(spacing: 16) {
                            Image(explorer.iconName)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 26, height: 26)
                            
                            Text(explorer.title)
                                .font(.subhead)
                                .foregroundColor(.dash.primaryText)
                            
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 12)
                        .background(Color.dash.secondaryBackground)
                        .cornerRadius(8)
                    }
                }
            }
            .padding(6)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(12)
            .shadow(color: .shadow, radius: 5, y: 2)
            .padding(.horizontal, 20)
            .padding(.bottom, 40)
            
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.dash.primaryBackground)
    }
}

enum BlockExplorer: String, CaseIterable, Identifiable {
    case blockchair
    case insight
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .blockchair:
            return "Blockchair"
        case .insight:
            return "Insight"
        }
    }
    
    var iconName: String {
        switch self {
        case .blockchair:
            return "blockchair_logo"
        case .insight:
            return "insight_logo"
        }
    }
}

#Preview {
    BlockExplorerSelectionView { _ in }
} 