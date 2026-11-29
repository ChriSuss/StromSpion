# ##
# LoadStromSpionData.m
# Loads data from InfluxDB using incremental delta loading and time-based chunking.
# ##

function data = LoadStromSpionData(secrets)
    disp('Loading StromSpion data...');

    # Set to true for quick debugging (limits read lines to 10000)
    DEBUG = false;

    # Set to true to force incremental check/update even if today's file already exists
    FORCE_UPDATE = false;

    # InfluxDB query chunk size in days (avoids high RAM usage on Raspberry Pi 3)
    CHUNK_DAYS = 30;

    if isfield(secrets, 'API_URL')
        disp(['Connecting to: ', secrets.API_URL]);
    end

    # Define the output file path in the current directory with date suffix
    today_date_str = datestr(now, 'yyyy_mm_dd');
    output_file = sprintf('data_influxdb_%s.csv', today_date_str);

    # Ensure API_CMD has time-based placeholders (%START% and %STOP%)
    api_cmd_template = secrets.API_CMD;
    if isempty(strfind(api_cmd_template, '%START%'))
        disp('Notice: API_CMD in secrets does not contain %START% placeholder. Adapting query for time-based chunking...');
        api_cmd_template = regexprep(api_cmd_template, 'range\s*\([^)]*\)', 'range(start: %START%, stop: %STOP%)');
        api_cmd_template = regexprep(api_cmd_template, '\|\s*>\s*limit\(n:\s*\d+\)\s*', '');
    end

    # Determine whether to query InfluxDB
    should_query = ~exist(output_file, 'file') || FORCE_UPDATE;

    if should_query
        # If output_file doesn't exist, search for the most recent existing data file as baseline
        if ~exist(output_file, 'file')
            files = dir('data_influxdb_*.csv');
            most_recent_file = '';
            if ~isempty(files)
                valid_idx = [];
                for k = 1:length(files)
                    if ~strcmp(files(k).name, output_file) && files(k).bytes > 0
                        valid_idx(end+1) = k;
                    end
                end
                if ~isempty(valid_idx)
                    [~, sort_idx] = sort([files(valid_idx).datenum], 'descend');
                    most_recent_file = files(valid_idx(sort_idx(1))).name;
                end
            end

            if ~isempty(most_recent_file)
                disp(sprintf('Found existing data file "%s". Copying as baseline for today...', most_recent_file));
                copyfile(most_recent_file, output_file);
            end
        end

        # Clean trailing empty lines from existing file before appending
        if exist(output_file, 'file')
            system(sprintf('sed -i "/^[[:space:]]*$/d" "%s" 2>/dev/null', output_file));
        end

        # Inspect output_file for the most recent timestamp
        start_dn = [];
        if exist(output_file, 'file')
            [status_tail, last_line] = system(sprintf('tail -n 10 "%s" | grep -E "^,_result," | tail -n 1', output_file));
            last_line = strtrim(last_line);
            if status_tail == 0 && ~isempty(last_line)
                parts = strsplit(last_line, ',');
                if length(parts) >= 4
                    ts_str = strtrim(parts{4});
                    try
                        y = str2double(ts_str(1:4));
                        m = str2double(ts_str(6:7));
                        d = str2double(ts_str(9:10));
                        H = str2double(ts_str(12:13));
                        M = str2double(ts_str(15:16));
                        S = str2double(ts_str(18:19));
                        # Advance 1 second so we do not re-fetch the last row
                        start_dn = datenum(y, m, d, H, M, S) + (1 / 86400);
                        disp(sprintf('Latest recorded data point: %s. Resuming query from: %s', ...
                             ts_str, datestr(start_dn, 'yyyy-mm-ddTHH:MM:SSZ')));
                    catch
                        warning('Could not parse timestamp from last line. Falling back to default start date.');
                    end
                end
            end
        end

        if isempty(start_dn)
            disp('No previous data records found. Starting initial backfill from 2025-12-01...');
            start_dn = datenum(2025, 12, 1, 0, 0, 0);
        end

        # Calculate current UTC time
        tm = gmtime(time());
        now_utc_dn = datenum(tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec);

        temp_chunk_file = 'temp_influx_chunk.csv';
        current_start_dn = start_dn;
        chunk_idx = 1;
        total_new_rows = 0;

        if current_start_dn < now_utc_dn
            disp(sprintf('Querying InfluxDB in %d-day chunks up to current time...', CHUNK_DAYS));
            while current_start_dn < now_utc_dn
                current_stop_dn = min(current_start_dn + CHUNK_DAYS, now_utc_dn);
                start_str = datestr(current_start_dn, 'yyyy-mm-ddTHH:MM:SSZ');

                # For the final chunk reaching current time, use 'now()' so InfluxDB queries up to execution time
                if current_stop_dn >= now_utc_dn
                    stop_str = 'now()';
                else
                    stop_str = datestr(current_stop_dn, 'yyyy-mm-ddTHH:MM:SSZ');
                end

                disp(sprintf('  Fetching chunk %d: %s -> %s ...', chunk_idx, start_str, stop_str));

                cmd_chunk = strrep(api_cmd_template, '%START%', start_str);
                cmd_chunk = strrep(cmd_chunk, '%STOP%', stop_str);
                exec_cmd = sprintf('%s -o %s', cmd_chunk, temp_chunk_file);

                [status, msg] = system(exec_cmd);
                if status ~= 0
                    warning(sprintf('cURL call failed for chunk %d (Status: %d).', chunk_idx, status));
                    break;
                end

                if ~exist(temp_chunk_file, 'file')
                    disp('No chunk file generated. Ending loop.');
                    break;
                end

                # Count data rows in chunk
                [~, count_out] = system(sprintf('grep -c -E "^,_result," "%s" 2>/dev/null || echo 0', temp_chunk_file));
                chunk_rows = str2double(strtrim(count_out));
                if isnan(chunk_rows)
                    chunk_rows = 0;
                end

                if chunk_rows > 0
                    file_info = dir(output_file);
                    if isempty(file_info) || file_info(1).bytes == 0
                        # Move chunk directly to output_file (preserves CSV header)
                        movefile(temp_chunk_file, output_file);
                    else
                        # Output file already exists: append data rows only (stripping CSV header)
                        system(sprintf('grep -E "^,_result," "%s" >> "%s"', temp_chunk_file, output_file));
                        delete(temp_chunk_file);
                    end
                    total_new_rows = total_new_rows + chunk_rows;
                    disp(sprintf('  Chunk %d: successfully added %d points.', chunk_idx, chunk_rows));
                else
                    disp(sprintf('  Chunk %d: 0 points returned.', chunk_idx));
                    if exist(temp_chunk_file, 'file')
                        delete(temp_chunk_file);
                    end
                end

                # If stop was now(), we have reached current time
                if strcmp(stop_str, 'now()')
                    break;
                end

                current_start_dn = current_stop_dn;
                chunk_idx = chunk_idx + 1;
            end

            # Clean trailing empty lines from final file
            if exist(output_file, 'file')
                system(sprintf('sed -i "/^[[:space:]]*$/d" "%s" 2>/dev/null', output_file));
            end
            disp(sprintf('Data query finished: %d new points added.', total_new_rows));
        else
            disp('Local data is already up to date.');
        end
    else
        disp(sprintf('Data file for today ("%s") already exists. Skipping database query.', output_file));
    end

    # Determine which file to read
    file_to_read = '';
    if exist(output_file, 'file')
        file_to_read = output_file;
    else
        # Read from the most recent available file
        files = dir('data_influxdb_*.csv');
        if ~isempty(files)
            [~, idx] = sort([files.datenum], 'descend');
            file_to_read = files(idx(1)).name;
            disp(['Today''s file is not available. Using most recent file: ', file_to_read]);
        end
    end

    # If file_to_read is empty, error out, else read the file
    if isempty(file_to_read)
        error('No data files available to read.');
    else
        disp(['Reading data from ', file_to_read, '...']);
        try
            pkg load io; # Ensure the io package is loaded for csv2cell
        catch
        end

        # Use csv2cell to correctly read strings (literals) and numbers without complex value confusion
        if DEBUG
            disp('DEBUG mode active: Reading first 10000 lines only.');
            data = csv2cell(file_to_read, 'A1:H10000');
        else
            data = csv2cell(file_to_read);
        end
        disp('Data loaded successfully.');
    end
end
