local M = {}

local utils = {}

--- Hash di un path per usare come chiave di persistenza
utils.hash_path = function(path)
    local hash = 5381
    for i = 1, #path do
        local c = string.byte(path, i)
        -- djb2 hash
        hash = ((hash * 33) + c) % 0x100000000
    end
    return string.format("nvim-dap-csharp-%x", hash)
end

--- Trova tutti i file .csproj nella workspace corrente
utils.parse_projects = function(workspace_root)
    local pattern = workspace_root .. '/**/*.csproj'
    local files = vim.fn.glob(pattern, true, true)
    local projects = {}

    for _, line in ipairs(files) do
        local basename = line:match('([^/\\]+)%.csproj$')
        if basename then
            table.insert(projects, { name = basename, csproj_path = line })
        end
    end

    return projects
end

--- Legge e parse i profili da Properties/launchSettings.json
utils.parse_launch_profiles = function(workspace_root)
    local settings_path = workspace_root .. '/Properties/launchSettings.json'

    local ok, content = pcall(vim.fn.readfile, settings_path)
    if not ok or not content then return {} end

    local json_str = table.concat(content, '\n')
    local ok2, parsed = pcall(vim.fn.json_decode, json_str)
    if not ok2 or type(parsed) ~= 'table' or not parsed.profiles then return {} end

    local profiles = {}
    for name, profile in pairs(parsed.profiles) do
        local lower_name = string.lower(name)
        if not string.find(lower_name, 'iis express') and not string.find(lower_name, 'iisexpress') then
            table.insert(profiles, { name = name, data = profile })
        end
    end

    return profiles
end

--- Cerca un DLL/EXE esistente come fallback
utils.find_first_dll = function(workspace_root)
    local patterns = {
        workspace_root .. '/bin/*/net*/**/*.dll',
        workspace_root .. '/bin/*/net*/**/*.exe',
        workspace_root .. '/**/bin/**/*.dll',
        workspace_root .. '/**/bin/**/*.exe',
    }

    for _, pattern in ipairs(patterns) do
        local files = vim.fn.glob(pattern, true, true)
        for _, file in ipairs(files) do
            if not string.find(file, "/ref/") and not string.find(file, "/analyzers/") then
                return file
            end
        end
    end

    return nil
end

--- Legge il nome assembly e il target framework da un file .csproj
utils.parse_csproj_metadata = function(csproj_path)
    local f = io.open(csproj_path, "r")
    if not f then return nil, nil end
    local content = f:read("*a")
    f:close()

    -- Estrai AssemblyName o RootNamespace
    local assembly_name = content:match('<AssemblyName%s*>(.-)</AssemblyName>')
    if not assembly_name then
        assembly_name = content:match('<RootNamespace%s*>(.-)</RootNamespace>')
    end
    if not assembly_name then
        -- Fallback: nome del file senza estensione
        assembly_name = csproj_path:match('([^/\\]+)%.csproj$')
    end

    -- Estrai TargetFramework (o prima dei TFM multipli)
    local tfm = content:match('<TargetFramework%s*>(.-)</TargetFramework>')
    if not tfm then
        tfm = content:match('<TargetFrameworks%s*>(.-)</TargetFrameworks>')
        if tfm then
            -- Prendi il primo TFM se multipli
            tfm = tfm:match('([^;]+)')
        end
    end

    return assembly_name, tfm
end

--- Estrae la directory base dal path del csproj (rimuove /NomeProgetto.csproj)
utils.get_csproj_dir = function(csproj_path)
    -- Rimuovi il nome del file .csproj dalla fine
    local dir = csproj_path:gsub("/[^/]+%.csproj$", "")
    return dir
end

--- Costruisce la configurazione DAP basata su progetto e profilo
utils.build_dap_config = function(project_name, profile_data, csproj_path)
    local config = {
        type = "coreclr",
        name = "launch - " .. project_name .. " [" .. (profile_data and profile_data.name or "manual") .. "]",
        request = "launch",
        env = {
            DOTNET_ENVIRONMENT = "Development",
            ASPNETCORE_ENVIRONMENT = "Development",
        },
    }

    -- Usa la directory del csproj come base per tutti i path e come cwd del debugger
    local base_dir = csproj_path and utils.get_csproj_dir(csproj_path) or vim.fn.getcwd()
    config.cwd = base_dir

    if not profile_data then
        -- Costruisci il path del DLL dal csproj e avvia direttamente
        local assembly_name, tfm = utils.parse_csproj_metadata(csproj_path)
        if assembly_name then
            if tfm then
                config.program = base_dir .. "/bin/Debug/" .. tfm .. "/" .. assembly_name .. ".dll"
            else
                config.program = base_dir .. "/bin/Debug/" .. assembly_name .. ".dll"
            end
        else
            local dll = utils.find_first_dll(vim.fn.getcwd())
            if dll then
                config.program = dll
            else
                vim.notify("Impossibile trovare il DLL del progetto: " .. project_name, "error")
                return nil
            end
        end
        require("dap").run(config)
        return nil
    end

    if profile_data.exePath then
        config.program = vim.fn.expand(profile_data.exePath)
    elseif profile_data.executable then
        config.program = vim.fn.expand(profile_data.executable)
    else
        -- Usa il csproj per costruire il path corretto del DLL
        local assembly_name, tfm = utils.parse_csproj_metadata(csproj_path)
        if assembly_name then
            if tfm then
                config.program = base_dir .. "/bin/Debug/" .. tfm .. "/" .. assembly_name .. ".dll"
            else
                config.program = base_dir .. "/bin/Debug/" .. assembly_name .. ".dll"
            end
        else
            local dll = utils.find_first_dll(vim.fn.getcwd())
            if dll then
                config.program = dll
            else
                config.program = vim.fn.getcwd() .. "/bin/Debug/" .. project_name .. ".dll"
            end
        end
    end

    -- Working directory dal profilo (se presente), altrimenti usa la directory del csproj
    if profile_data.workingDirectory then
        config.cwd = vim.fn.expand(profile_data.workingDirectory)
    end

    if profile_data.targetArgs then
        config.programArgs = profile_data.targetArgs
    end
    if profile_data.commandName then
        if string.lower(profile_data.commandName) == "aspnetcore" or
           string.lower(profile_data.commandName) == "web" then
            config.stopOnEntry = false
        end
    end

    return config
end


--- Persistenza dell'ultimo run
local persist_file

utils.init_persist = function()
    local state_path = vim.fn.stdpath("state")
    persist_file = state_path .. "/nvim-dap-csharp-last-run.json"

    local ok, err = vim.loop.fs_mkdir(state_path, 0755)
    if not ok and err ~= "EEXIST" then
        vim.loop.fs_mkdir(state_path, 0755)
    end

    return utils._load_last_runs()
end

utils._load_last_runs = function()
    local f = io.open(persist_file, "r")
    if not f then return {} end
    local content = f:read("*a")
    f:close()

    local ok, decoded = pcall(vim.fn.json_decode, content)
    if not ok or type(decoded) ~= 'table' then return {} end
    return decoded
end

utils._save_last_runs = function(data)
    local f = io.open(persist_file, "w")
    if not f then return end
    local json_str = vim.fn.json_encode(data)
    f:write(json_str)
    f:close()
end

utils.get_last_run = function(workspace_hash)
    local data = utils._load_last_runs()
    local entry = data[workspace_hash]
    if not entry then return nil end

    local age = os.time(nil) - (entry.timestamp or 0)
    if age > 86400 then
        utils.persist_last_run(workspace_hash, nil, nil)
        return nil
    end

    return entry
end

utils.persist_last_run = function(workspace_hash, project_name, profile_name)
    local data = utils._load_last_runs()
    if project_name and profile_name then
        data[workspace_hash] = {
            project = project_name,
            profile = profile_name,
            timestamp = os.time(nil),
        }
    else
        data[workspace_hash] = nil
    end
    utils._save_last_runs(data)
end

--- Wrapper asincrono per vim.ui.select con callback
utils.select_async = function(opts, callback)
    local items = opts.items
    local display_items = {}
    for i, item in ipairs(items) do
        display_items[i] = opts.format_item(item)
    end

    -- Usa inputlist che è sincrono e non blocca Neovim
    local idx = vim.fn.inputlist(display_items)
    if idx < 1 or idx > #items then
        callback(nil)
    else
        callback(items[idx])
    end
end

--- Verifica se ci sono progetti C# nella workspace corrente
M.has_projects = function()
    local projects = utils.parse_projects(vim.fn.getcwd())
    return #projects > 0
end

--- Entry point: avvia il selector progetto/profilo e il debug
M.launch = function()
    local ws = vim.fn.getcwd()
    local hash = utils.hash_path(ws)

    -- Controlla se c'è un ultimo run valido
    local last_run = utils.get_last_run(hash)

    if last_run then
        local projects = utils.parse_projects(ws)
        local project_match = nil
        for _, proj in ipairs(projects) do
            if proj.name == last_run.project then
                project_match = proj
                break
            end
        end

        if project_match then
            local profiles = utils.parse_launch_profiles(ws)
            local profile_match = nil
            for _, prof in ipairs(profiles) do
                if prof.name == last_run.profile then
                    profile_match = prof
                    break
                end
            end

            if profile_match then
                local config = utils.build_dap_config(project_match.name, profile_match.data, project_match.csproj_path)
                require("dap").run(config)
                vim.notify("Riavvio: " .. last_run.project .. " [" .. last_run.profile .. "]", "info")
                return
            end
        end
    end

    -- 1. Trova progetti C#
    local projects = utils.parse_projects(ws)
    if #projects == 0 then
        vim.notify("Nessun progetto C# trovato nella workspace", "warning")
        return
    end

    -- 2. Seleziona progetto (inputlist numerico)
    local selected_project = nil
    utils.select_async({
        items = projects,
        format_item = function(item)
            if last_run and last_run.project == item.name then
                return "  " .. item.name .. "  [ultimo]"
            end
            return "  " .. item.name
        end,
    }, function(choice)
        selected_project = choice
        -- 3. Trova profili del progetto
        local profiles = utils.parse_launch_profiles(ws)

        -- 4. Se non ci sono profili (nessun launchSettings.json o vuoto), avvia direttamente
        if #profiles == 0 then
            utils.build_dap_config(selected_project.name, nil, selected_project.csproj_path)
            return
        end

        -- 5. Seleziona profilo (inputlist numerico)
        local selected_profile = nil
        utils.select_async({
            items = profiles,
            format_item = function(item)
                if last_run and last_run.profile == item.name then
                    return "  " .. item.name .. "  [ultimo]"
                end
                return "  " .. item.name
            end,
        }, function(choice2)
            selected_profile = choice2

            if not selected_profile then return end

            -- 6. Costruisci e avvia DAP
            local config = utils.build_dap_config(selected_project.name, selected_profile.data, selected_project.csproj_path)
            require("dap").run(config)

            -- 7. Salva come ultimo run
            utils.persist_last_run(hash, selected_project.name, selected_profile.name)
        end)
    end)
end

--- Inizializza la persistenza quando il modulo viene caricato
utils.init_persist()

return M
