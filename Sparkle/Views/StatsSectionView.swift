//
//  StatsSectionView.swift
//  Sparkle
//
//  Reusable statistics section and card views
//

import SwiftUI

struct StatsSectionView: View {
    let title: String
    let icon: String
    let stats: RecordingStatistics
    let recordingCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
            }

            LazyVGrid(columns: [
                GridItem(.flexible()),
                GridItem(.flexible())
            ], spacing: 12) {
                StatCardView(
                    title: "Recordings",
                    value: "\(recordingCount)",
                    icon: "waveform",
                    color: .blue
                )

                StatCardView(
                    title: "Duration",
                    value: stats.formattedDuration,
                    icon: "clock.fill",
                    color: .orange
                )

                StatCardView(
                    title: "Words",
                    value: stats.formattedWordCount,
                    icon: "text.word.spacing",
                    color: .green
                )

                StatCardView(
                    title: "Speed",
                    value: "\(stats.formattedWordsPerMinute) w/m",
                    icon: "speedometer",
                    color: .purple
                )

                StatCardView(
                    title: "Time Saved",
                    value: stats.formattedTimeSaved,
                    icon: "arrow.up.circle.fill",
                    color: .pink
                )
            }
        }
        .padding()
        .background(.quaternary.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct StatCardView: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(value)
                .font(.title3)
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
