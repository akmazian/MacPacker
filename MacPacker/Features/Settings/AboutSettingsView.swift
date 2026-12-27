//
//  AboutSettingsView.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 12.04.26.
//

import SwiftUI

struct AboutSettingsView: View {
    @Environment(\.openURL) private var openURL
    
    var body: some View {
        VStack(alignment: .leading) {
            HStack(alignment: .top) {
                Image(nsImage: .appIcon(size: 128))
                
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading) {
                        Text(Bundle.main.displayName)
                            .font(.largeTitle)
                            .fontWeight(.light)
                        Text(Bundle.main.appVersionLong)
                            .font(.title2)
                            .fontWeight(.light)
                            .foregroundStyle(.secondary)
                    }
                    
                    HStack {
                        Button {
                            openURL(Constants.changelogURL)
                        } label: {
                            Text(.commonWhatsNew)
                        }
                    }
                    
                    Text(verbatim: "© 2023-2026 Stephan Arenswald")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "Licensed under the GNU General Public License v3.0 (GPL-3.0-or-later). This is free software: you can redistribute it and/or modify it under the terms of the GPL.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "No warranty. See LICENSE for details.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 24)
            }
            .padding(.leading, 32)
            
            Spacer()
            
            Divider()
                .padding(.vertical, 16)
            
            HStack {
                Button {
                    AckWindowController().show()
                } label: {
                    Text(.commonAcknowledgements)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                
                Button {
                    openURL(Constants.privacyURL)
                } label: {
                    Text(.commonPrivacy)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                
                Button {
                    openURL(Constants.termsURL)
                } label: {
                    Text(.commonTerms)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                
                Button {
                    openURL(Constants.imprintURL)
                } label: {
                    Text(.commonImprint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                
                Spacer()
                
                Button {
                    openURL(Constants.homepageURL)
                } label: {
                    Text(.commonWebsite)
                }
                
                Button {
                    openURL(URL(string: "mailto:\(Constants.supportMail)")!)
                } label: {
                    Text(.contact)
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 24)
    }
}

#Preview {
    AboutSettingsView()
        .frame(width: 640, height: 480)
}
