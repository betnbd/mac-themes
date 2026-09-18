import Foundation
import Darwin
import ThemeCore

extension AdditionalIntegrations {
    func tuiFolder(_ app: AdditionalIntegration) throws -> URL {
        let configRoot: URL
        if home == FileManager.default.homeDirectoryForCurrentUser,
           let path = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], path.hasPrefix("/") {
            configRoot = URL(fileURLWithPath: path)
        } else { configRoot = xdg }
        if app == .neovim {
            let name = home == FileManager.default.homeDirectoryForCurrentUser ? ProcessInfo.processInfo.environment["NVIM_APPNAME"] ?? "nvim" : "nvim"
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw ThemeError.message("Use integration-locations.json to select this Neovim configuration.")
            }
            return try location("neovim", fallback: configRoot.appendingPathComponent(name)).resolvingSymlinksInPath()
        }
        return try location("btop", fallback: configRoot.appendingPathComponent("btop/btop.conf")).resolvingSymlinksInPath()
    }

    func tuiAvailable(_ app: AdditionalIntegration) throws -> Bool {
        guard app == .neovim || app == .btop else { return false }
        let target = try tuiFolder(app)
        return executable(app == .neovim ? "nvim" : "btop") != nil || files.fileExists(atPath: target.path)
    }

    func applyTUI(_ theme: Theme, to app: AdditionalIntegration) throws -> String {
        let colors = theme.palette + [theme.background, theme.foreground, theme.accent, theme.cursor, theme.selection]
        guard theme.palette.count == 16, colors.allSatisfy({ $0.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil }) else {
            throw ThemeError.message("A complete palette of 16 hexadecimal RGB colors is required.")
        }
        guard app == .neovim || app == .btop else { throw ThemeError.message("Unsupported terminal application.") }
        let target = try tuiFolder(app)
        if app == .neovim {
            let plugin = target.appendingPathComponent("plugin/mac-themes.lua")
            try generated(plugin, app: app, content: AdditionalPalette.neovim(theme))
            return refreshNeovim(plugin)
        }
        let themeURL = target.deletingLastPathComponent().appendingPathComponent("themes/mac-themes.theme")
        guard themeURL.path.rangeOfCharacter(from: CharacterSet(charactersIn: "\"\\\n\r")) == nil else {
            throw ThemeError.message("btop's theme path contains an unsupported character.")
        }
        // Check the selection before changing the palette, so a conflicting config
        // cannot change the colors in an already managed session.
        let source = try read(target, fallback: "")
        let current = try PaletteScalar.raw(source, path: ["color_theme"])
        if let field = state.apps[app.rawValue]?.first(where: { $0.path == target.path })?.fields.first(where: { $0.path == ["color_theme"] }) {
            guard current == field.applied || current == field.original || current == field.previous else {
                throw ThemeError.message("btop.conf: color_theme changed outside Mac Themes. Restore/review it first.")
            }
        }
        _ = try PaletteScalar.setting(source, path: ["color_theme"], raw: " \"\(themeURL.path)\"")
        try generated(themeURL, app: app, content: AdditionalPalette.btop(theme))
        try change(target, app: app, format: "scalar", values: [(["color_theme"], " \"\(themeURL.path)\"")])
        return refresh(app)
    }

    func change(_ url: URL, app: AdditionalIntegration, format: String, values: [([String], String)]) throws {
        let url = url.resolvingSymlinksInPath(), old = try read(url, fallback: format == "json" ? "{}\n" : "")
        var backups = state.apps[app.rawValue] ?? []
        var backup = backups.first(where: { $0.path == url.path }) ?? PaletteFileBackup(path: url.path, format: format, original: files.fileExists(atPath: url.path) ? old : nil)
        var updated = old
        for (path, value) in values {
            let current = try format == "json" ? PaletteJSON.raw(updated, path: path) : PaletteScalar.raw(updated, path: path)
            if let index = backup.fields.firstIndex(where: { $0.path == path }) {
                guard current == backup.fields[index].applied || current == backup.fields[index].original || current == backup.fields[index].previous else { throw ThemeError.message("\(url.lastPathComponent): \(path.joined(separator: ".")) changed outside Mac Themes. Restore/review it first.") }
                backup.fields[index].previous = current
                backup.fields[index].applied = value
            } else { backup.fields.append(PaletteFieldBackup(path: path, original: current, applied: value, previous: current)) }
            updated = try format == "json" ? PaletteJSON.setting(updated, path: path, raw: value) : PaletteScalar.setting(updated, path: path, raw: value)
        }
        backups.removeAll { $0.path == url.path }; backups.append(backup); state.apps[app.rawValue] = backups
        try save(); try ManagedConfig.write(updated, to: url)
    }
    func generated(_ url: URL, app: AdditionalIntegration, content: String) throws {
        let url = url.resolvingSymlinksInPath(), current = try fileReader.text(at: url)
        var backups = state.apps[app.rawValue] ?? []
        var backup = backups.first(where: { $0.path == url.path }) ?? PaletteFileBackup(path: url.path, format: "file", original: current)
        if let applied = backup.applied, current != applied && current != backup.original && current != backup.previous { throw ThemeError.message("\(url.lastPathComponent) changed outside Mac Themes. Backup retained.") }
        backup.previous = current
        backup.applied = content
        backups.removeAll { $0.path == url.path }; backups.append(backup); state.apps[app.rawValue] = backups
        try save(); try ManagedConfig.write(content, to: url)
    }
    func refreshNeovim(_ plugin: URL, serverURLs: [URL]? = nil) -> String {
        guard live, let nvim = executable("nvim") else { return "Saved · palette loads when Neovim starts" }
        var sockets: [URL] = serverURLs ?? []
        if serverURLs == nil {
            if let socket = ProcessInfo.processInfo.environment["NVIM"], socket.hasPrefix("/") { sockets.append(URL(fileURLWithPath: socket)) }
            let temp = FileManager.default.temporaryDirectory
            if let entries = try? files.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
                for folder in entries where folder.lastPathComponent.hasPrefix("nvim.") {
                    if let e = files.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
                        for case let path as URL in e {
                            if sockets.count >= 100 { break }
                            if (try? files.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType) == .typeSocket { sockets.append(path) }
                        }
                    }
                }
            }
        }
        // A server for another NVIM_APPNAME must not receive this configuration.
        let config = plugin.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path
        let lua = "(function() if (vim.uv or vim.loop).fs_realpath(vim.fn.stdpath('config')) == (vim.uv or vim.loop).fs_realpath(" + (try! PaletteJSON.literal(config)) + ") then dofile(" + (try! PaletteJSON.literal(plugin.path)) + ") return 1 end return 0 end)()"
        let expression = "luaeval('" + lua.replacingOccurrences(of: "'", with: "''") + "')"
        let ownedSockets = sockets.filter { ((try? files.attributesOfItem(atPath: $0.path)[.ownerAccountID]) as? NSNumber)?.uint32Value == getuid() }
        let accepted = Set(ownedSockets).prefix(16).filter { (try? run(nvim, ["--server", $0.path, "--remote-expr", expression]).trimmingCharacters(in: .whitespacesAndNewlines)) == "1" }.count
        return accepted > 0 ? "Applied · \(accepted) Neovim server(s); palette watches future changes" : "Saved · restart Neovim once to enable automatic theme updates"
    }
    func location(_ key: String, fallback: URL) throws -> URL {
        guard let data = try fileReader.data(at: configuredLocations) else { return fallback }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let path = object?[key] as? String else { return fallback }
        guard path.hasPrefix("/") else { throw ThemeError.message("Integration location \(key) must be an absolute path.") }
        return URL(fileURLWithPath: path)
    }
}

enum AdditionalPalette {
    static func btop(_ t: Theme) -> String {
        var values = ["main_bg": t.background, "main_fg": t.foreground, "title": t.foreground, "hi_fg": t.accent, "selected_bg": t.selection, "selected_fg": t.foreground, "inactive_fg": t.palette[8], "graph_text": t.foreground, "meter_bg": t.palette[8], "proc_misc": t.palette[6], "cpu_box": t.accent, "mem_box": t.palette[2], "net_box": t.palette[5], "proc_box": t.palette[4], "div_line": t.palette[8]]
        let gradients = ["temp": [2, 3, 1], "cpu": [6, 4, 5], "free": [5, 4, 6], "cached": [4, 6, 5], "available": [3, 1, 1], "used": [2, 6, 4], "download": [3, 1, 1], "upload": [2, 6, 4], "process": [6, 4, 5]]
        for (name, indices) in gradients {
            for (suffix, index) in zip(["start", "mid", "end"], indices) { values[name + "_" + suffix] = t.palette[index] }
        }
        return "# Generated by Mac Themes\n" + values.sorted(by: { $0.key < $1.key }).map { "theme[\($0.key)] = \"\($0.value)\"" }.joined(separator: "\n") + "\n"
    }
    static func neovim(_ t: Theme) -> String {
        var groups = ["Normal": (t.foreground, t.background), "NormalFloat": (t.foreground, t.background), "Comment": (t.palette[8], "NONE"), "String": (t.palette[2], "NONE"), "Number": (t.palette[3], "NONE"), "Constant": (t.palette[3], "NONE"), "Statement": (t.palette[5], "NONE"), "Identifier": (t.palette[4], "NONE"), "Function": (t.palette[4], "NONE"), "Type": (t.palette[3], "NONE"), "Special": (t.palette[6], "NONE"), "LineNr": (t.palette[8], "NONE"), "CursorLineNr": (t.accent, "NONE"), "Visual": (t.foreground, t.selection), "Cursor": (t.background, t.cursor), "StatusLine": (t.background, t.accent), "Pmenu": (t.foreground, t.background), "PmenuSel": (t.foreground, t.selection), "DiagnosticError": (t.palette[1], "NONE"), "DiagnosticWarn": (t.palette[3], "NONE"), "DiagnosticInfo": (t.palette[4], "NONE"), "DiagnosticHint": (t.palette[6], "NONE")]
        for name in ["NormalNC", "SignColumn", "EndOfBuffer", "MsgArea", "WinBar", "WinBarNC", "TabLineFill"] { groups[name] = (t.foreground, t.background) }
        for name in ["CursorLine", "ColorColumn", "Folded", "StatusLineNC", "TabLine"] { groups[name] = (t.foreground, t.selection) }
        for name in ["WinSeparator", "FloatBorder", "NonText", "Whitespace", "FoldColumn"] { groups[name] = (t.palette[8], "NONE") }
        for name in ["Search", "IncSearch", "CurSearch", "TabLineSel", "WildMenu"] { groups[name] = (t.background, t.accent) }
        for name in ["Boolean", "Float", "PreProc", "@number", "@boolean", "@constant", "@type"] { groups[name] = (t.palette[3], "NONE") }
        for name in ["@keyword", "@keyword.function", "@keyword.return"] { groups[name] = (t.palette[5], "NONE") }
        for name in ["@string", "@string.special", "DiffAdd", "Added"] { groups[name] = (t.palette[2], name == "DiffAdd" ? t.selection : "NONE") }
        for name in ["@function", "@function.call", "@function.method", "Title", "Directory", "DiffChange", "Changed"] { groups[name] = (t.palette[4], name == "DiffChange" ? t.selection : "NONE") }
        for name in ["@variable", "@property"] { groups[name] = (t.foreground, "NONE") }
        for name in ["@comment", "@punctuation.delimiter"] { groups[name] = (t.palette[8], "NONE") }
        for name in ["Operator", "@operator", "@variable.builtin", "@tag", "SpecialKey"] { groups[name] = (t.palette[6], "NONE") }
        for name in ["Error", "ErrorMsg", "DiffDelete", "Removed"] { groups[name] = (t.palette[1], name == "DiffDelete" ? t.selection : "NONE") }
        groups["WarningMsg"] = (t.palette[3], "NONE")
        groups["DiffText"] = (t.background, t.palette[4])
        groups["MatchParen"] = (t.accent, t.selection)
        groups["Todo"] = (t.background, t.palette[3])
        let lines = groups.sorted(by: { $0.key < $1.key }).map { "vim.api.nvim_set_hl(0, '\($0.key)', {fg='\($0.value.0)', bg='\($0.value.1)'})" }
        return """
        -- Generated by Mac Themes. Only color literals are imported from external themes.
        if _G.mac_themes_loading then return end
        _G.mac_themes_loading = true
        local path = debug.getinfo(1, 'S').source:sub(2)
        if not _G.mac_themes_original then
          local old = { name = vim.g.colors_name, background = vim.o.background, truecolor = vim.o.termguicolors, terminal = {}, highlights = {} }
          for i = 0, 15 do old.terminal[i] = vim.g['terminal_color_' .. i] end
          old.highlights = vim.api.nvim_get_hl(0, {})
          _G.mac_themes_original = old
        end
        vim.g.colors_name = nil
        vim.o.termguicolors = true
        vim.o.background = '\(t.isLight ? "light" : "dark")'
        vim.cmd('highlight clear')
        vim.g.colors_name = 'mac-themes'
        \(lines.joined(separator: "\n"))
        \(t.palette.enumerated().map { "vim.g.terminal_color_\($0.offset) = '\($0.element)'" }.joined(separator: "\n"))
        -- LazyVim and other plugin managers can load their scheme after plugins.
        local group = vim.api.nvim_create_augroup('MacThemesPalette', { clear = true })
        vim.api.nvim_create_autocmd({ 'VimEnter', 'ColorScheme' }, {
          group = group,
          callback = function()
            if not _G.mac_themes_loading and vim.fn.filereadable(path) == 1 then dofile(path) end
          end,
        })
        pcall(vim.api.nvim_exec_autocmds, 'ColorScheme', { pattern = 'mac-themes', modeline = false })
        _G.mac_themes_loading = nil
        if _G.mac_themes_watcher and _G.mac_themes_watcher_version ~= 2 then
          _G.mac_themes_watcher:stop()
          _G.mac_themes_watcher:close()
          _G.mac_themes_watcher = nil
        end
        if not _G.mac_themes_watcher then
          _G.mac_themes_watcher_version = 2
          local uv = vim.uv or vim.loop
          local watcher = uv.new_fs_event()
          _G.mac_themes_watcher = watcher
          watcher:start(vim.fn.fnamemodify(path, ':h'), {}, vim.schedule_wrap(function(_, filename)
            if filename and filename ~= vim.fn.fnamemodify(path, ':t') then return end
            if _G.mac_themes_watcher ~= watcher then return end
            if vim.fn.filereadable(path) == 1 then pcall(dofile, path)
            else
              watcher:stop(); watcher:close(); _G.mac_themes_watcher = nil
              vim.api.nvim_del_augroup_by_name('MacThemesPalette')
              local old = _G.mac_themes_original
              if old and vim.g.colors_name == 'mac-themes' then
                vim.g.colors_name = nil
                vim.o.background = old.background
                vim.cmd("highlight clear")
                vim.o.termguicolors = old.truecolor
                for name, value in pairs(old.highlights) do vim.api.nvim_set_hl(0, name, value) end
                for i = 0, 15 do vim.g['terminal_color_' .. i] = old.terminal[i] end
                vim.g.colors_name = old.name
              end
              _G.mac_themes_original = nil
            end
          end))
        end
        """ + "\n"
    }
}
