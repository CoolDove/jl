#load "args_reader.jai";
#load "utils.jai";
#load "config.jai";
#load "console.jai";
#load "crypto.jai";
#load "credential.jai";
#load "time.jai";
#load "jl.jai";
#load "backup.jai";

process_edit : Process;

jlfile : JlFile;

matched_records : [..]*JlRecord; // No need to free~

info : struct {
	all     : int;
	loaded  : int;
	editted : int;
}

runinfo :struct {
	target_file  : string;

	filter_specified    : bool;
	operation_specified : bool;
	only_today          : bool;
	recent              : bool;
	time_filter         : struct {
		activate   : bool;
		small      : Date;
		big        : Date;
	};

	// password : string;
	password_sha256 : [32]u8;
	file_is_encrypted : bool;
	// The format version the file was read with, so the save path can tell
	// whether it is about to be silently upgraded.
	enc_version : Enc_Version;

	create_mode  : bool;

	operation    : OperationMode;
	OperationMode :: enum u8 {
		Edit;
		ListTags;
		Print;
	}
}

now : Calendar_Time;
now_date : Date;

// JL_VERSION is provided by build.jai, which resolves it from the nearest git
// tag at build time (and falls back when git information is unavailable).

main :: () {
	#if false { // test read input
		print("Input: ");
		read := read_stdin(true);
		print("What i read: [%]\n", read);
		exit(0);
	}
	#if false {// test encryption
		secret : string;
		assert(test_encryption(*secret));
		print("secret:\n%\n", secret);
	}
	now = to_calendar(current_time_consensus(), .LOCAL);
	now_date = date_from_calendar(now);

	init_console();

	args := get_command_line_arguments();

	// ** help and version exit before touching the jl file
	for args {
		if it_index == 0 continue;
		if it == "--version" || it == "--v" {
			print("jl %\n", JL_VERSION);
			exit(0);
		}
		if it == "--help" || it == "--h" {
			print("jl %\n\n%", JL_VERSION, HELP_STRING);
			exit(0);
		}
	}

	jlfolder := get_jl_directory();
	make_directory_if_it_does_not_exist(jlfolder);

	// @Temporary: We will have a config file.
	runinfo.target_file = to_string(getenv("JLDEFAULTFILE"));
	if runinfo.target_file.data == null {
		runinfo.target_file = get_jl_filepath("default.jl"); // No free!
	}
	print("Load jlfile from '%' .\n", runinfo.target_file);

	runinfo.create_mode = args.count == 1;

	// ** filtering
	tags :[..]string; defer free(tags.data);
	// NOTE: If the filter is not specified, we load all the records.
	// Running `jl` with no argument, will lead to create mode.
	for args {
		if it_index == 0 continue;
		if it[0] == #char "@" {
			array_add(*tags, it);
			runinfo.filter_specified = true;
		} else if it == "-today" || it == "-t" {// @Temporary: We will have a better time filtering.
			runinfo.only_today = true;
			runinfo.filter_specified = true;
		} else if it == "-recent" || it == "-r" {// @Temporary: We will have a better time filtering.
			runinfo.recent = true;
			runinfo.filter_specified = true;
		} else if it == "--e" || it == "--edit" {
			runinfo.operation = .Edit;
			runinfo.operation_specified = true;
		} else if it == "--p" || it == "--print" {
			runinfo.operation = .Print;
			runinfo.operation_specified = true;
		} else if it == "--t" || it == "--tags" {
			runinfo.operation = .ListTags;
			runinfo.operation_specified = true;
		} else if it == "--check" {// check password, in case i forget
			operation_check_password();
			exit(0);
		} else if it == "--decrypt" {
			operation_decrypt();// pre pass
			exit(0);
		} else if it == "--save-key" {
			operation_save_key();// pre pass
			exit(0);
		} else if it == "--encrypt-save-key" {
			operation_encrypt(true);// pre pass
			exit(0);
		} else if it == "--encrypt" {
			operation_encrypt(false);// pre pass
			exit(0);
		} else if it == "--backup-list" {
			operation_backup_list();// hidden feature
			exit(0);
		} else if it == "--backup-clear" {
			operation_backup_clear();// hidden feature
			exit(0);
		} else if try_parse_time_filter_group(it, *runinfo.time_filter.small, *runinfo.time_filter.big, "only_small") {
			runinfo.time_filter.activate = true;
			runinfo.filter_specified = true;
			if only_small {
				runinfo.time_filter.big = now_date;
			}
		} else {
			print("Unknown arguments.\n");
			exit(0);
		}
	}

	// ** load file
	file_content, file_read_good := read_entire_file(runinfo.target_file, log_errors=false);
	defer if file_read_good free(file_content);

	if !file_read_good {
		if confirm_yn(tprint("File \e[31m%\e[39m doesn't exist, create?", runinfo.target_file)) {
			path, _, _, _ := path_decomp(runinfo.target_file);
			make_directory_if_it_does_not_exist(path, true);
			runinfo.create_mode = true;
			write_entire_file(runinfo.target_file, "");
		} else {
			log_error("Can't read file '%'.", runinfo.target_file);
			exit(1);
		}
	}

	content : string;
	if is_data_jl_encrypted(xx file_content) { // load encrypted file
		#if DEBUG region_timer("Decrypt");
		using runinfo;
		file_is_encrypted = true;

		key_ok, credential_found := try_get_stored_key(target_file, *password_sha256);
		if !key_ok {
			if credential_found {
				print_stored_key_error(true);
				exit(0);
			}
			print("Password:");
			password_sha256 = sha256(read_pswd(allocator=temp));
		}
		data, decrypt_ok, version, dec_error := jl_decrypt(xx file_content, password_sha256);
		if !decrypt_ok {
			if print_encryption_error(dec_error) exit(0);
			if key_ok {
				print_stored_key_error(credential_found);
			} else {
				print("Wrong password.\n");
			}
			exit(0);
		} else {
			enc_version = version;
			content = xx data;
		}
	} else {
		content = file_content;
	}

	timer_parse := timer_begin("Parse");

	jlfile = jlfile_parse(content); defer jlfile_release(*jlfile);
	info.all = jlfile.records.count;

	#if DEBUG timer_end(*timer_parse);

	timer_filter_and_sort : MiniTimer;
	#if DEBUG timer_filter_and_sort = timer_begin("Filter and Sort");
	if runinfo.filter_specified {
		time_filter_begin : Calendar_Time;
		time_filter_end   : Calendar_Time;
		time_filter_begin_apollo : Apollo_Time;
		time_filter_end_apollo   : Apollo_Time;
		if runinfo.time_filter.activate {
			using runinfo.time_filter;
			time_filter_begin = date_to_calendar(small);
			time_filter_end = date_to_calendar(big);
			time_filter_end.hour = 23;
			time_filter_end.minute = 59;
			time_filter_end.second = 59;
			time_filter_begin_apollo = calendar_to_apollo(time_filter_begin);
			time_filter_end_apollo = calendar_to_apollo(time_filter_end);
		}
		for * jlfile.records {
			_, title_line, _ := split_from_left(it.content, #char "\n");
			match := true;
			if runinfo.time_filter.activate {
				if it.apollo_time < time_filter_begin_apollo || it.apollo_time > time_filter_end_apollo {
					match = false;
				}
			} else if runinfo.recent {
				record_date := date_from_calendar(it.time);
				#import "Math";
				distance := abs(total_days(now_date) - total_days(record_date));
				if distance > 3 {
					match = false;
				}
			} else if runinfo.only_today && !is_same_day(it.time, now) {
				match = false;
			}
			if match for tag: tags {
				if find_substring(title_line, tag) < 0 {
					match = false;
					break;
				}
			}
			if match {
				array_add(*matched_records, it);
			} else {
				it.exclude = true;
			}
		}
	} else {
		for * jlfile.records array_add(*matched_records, it);
	}

	quick_sort(matched_records, (a: *JlRecord, b: *JlRecord) -> int {
		if a.apollo_time > b.apollo_time return -1;
		if a.apollo_time < b.apollo_time return  1;
		return 0;
	});
	#if DEBUG timer_end(*timer_filter_and_sort);

	if #complete runinfo.operation == {
		case .Edit;
			operation_edit();
		case .Print;
			operation_print();
		case .ListTags;
			operation_list_tags();
	}
}

parse_time_filter :: (s: string) -> (ok:bool, dt:Date, consume:int) {
	str := s;

	value : int;
	unit  : u8;
	consume : int;
	ct : Calendar_Time;
	future : bool;

	ok : bool;

	if str[0] == "+" {
		str.data += 1;
		str.count -= 1;
		consume += 1;
		future = true;
	}

	value, ok, str = string_to_int(str);
	consume += s.count - str.count;
	if !ok return false, .{}, 0;
	if str.count == 0 return false, .{}, 0;
	unit = str[0];
	consume += 1;
	dt := now_date;
	days := total_days(dt);
	if unit == "d" {
		if future {
			days += value;
		} else {
			days -= value;
		}
		return true, date_from_total_days(days), consume;
	} else if unit == "w" {
		if future {
			days += value * 7;
		} else {
			days -= value * 7;
		}
		return true, date_from_total_days(days), consume;
	} else if unit == "m" {
		dt.day = 0;
		for 0..value-1 {
			if future {
				if dt.month == 11 {
					dt.year += 1;
					dt.month = 0;
				} else {
					dt.month += 1;
				}
			} else {
				if dt.month == 0 {
					dt.year -= 1;
					dt.month = 11;
				} else {
					dt.month -= 1;
				}
			}
		}
		return true, dt, consume;
	} else if unit == "y" {
		dt.day = 0;
		dt.month = 0;
		if future {
			dt.year += value;
		} else {
			dt.year -= value;
		}
		return true, dt, consume;
	} else {
		return false, .{}, 0;
	}
}

try_parse_time_filter_group :: (s: string, small: *Date, big: *Date, $define_only_small_symbol: string="", sep:= #char ":") -> bool #expand {
	ok, _small, _big, _consume, _only_small := parse_time_filter_group(s, sep);
	if !ok  return false;
	if small != null  small.* = _small;
	if big   != null  big.*   = _big;
	// TODO: This is terrible, I do this just for fun. Change this to a cleaner version if continue working on this stuff.
	#if define_only_small_symbol != "" #insert -> string { return tprint("`% := _only_small;", define_only_small_symbol); }
	return true;
}
parse_time_filter_group :: (s: string, sep:= #char ":") -> (ok:bool, small:Date, big: Date, consume:int, only_small:bool) {
	str := s;
	step :: (d: int) #expand {
		str.data += d;
		str.count -= d;
	}

	left_ok, left_dt, left_consume := parse_time_filter(str);
	if !left_ok return false, .{}, .{}, 0, false;
	step(left_consume);

	if str.count <= 0 || str[0] != sep  return true, left_dt, .{}, s.count - str.count, true;
	step(1);

	right_ok, right_dt, right_consume := parse_time_filter(str);
	if !right_ok  return false, .{}, .{}, 0, false;
	step(left_consume);

	left_days := total_days(left_dt);
	right_days := total_days(right_dt);

	consume := s.count - str.count;
	if left_days < right_days  return true, left_dt, right_dt, consume, false;
	else  return true, right_dt, left_dt, consume, false;
}

operation_edit :: () {
	// ** get editor
	#if OS == .WINDOWS {
		default_editor :*u8: "notepade.exe";
	} else {
		default_editor :*u8: null;
	}

	editor :*u8= getenv("JLEDITOR");
	if editor == null editor = getenv("EDITOR");
	if editor == null editor = default_editor;
	assert(editor!=null, "No editor available.");
	editor_str := to_string(editor);

	// ** run the editor
	edit_file := get_jl_filepath("~edit.jl"); defer free(edit_file.data);
	if file_exists(edit_file) {
		log_error("File '%' exists, there's probably another jl process editing it. If there isn't, you can manually delete it.", edit_file);
		return;
	}
	{// ** create the edit file
		edfile := file_open(edit_file, for_writing=true, keep_existing_content=false);
		defer file_close(*edfile);
		if runinfo.create_mode {
			// Write the `[now]` tag so the timestamp is filled in when editing
			// is finished, not when the edit file is created.
			now_tag : Special_Time_Tag = .now;
			file_write(*edfile, tprint("[%] ", now_tag));
		} else {
			for matched_records {
				file_write(*edfile, it.content);
				file_write(*edfile, "\n");
			}
			info.loaded = matched_records.count;
		}
	}

	tempfile_before_edit := read_entire_file(edit_file); defer free(tempfile_before_edit);
	before_sha := sha256(tempfile_before_edit);

	// ** begin and wait for editting
	if !create_process(*process_edit, editor_str, edit_file) {
		log_error("Failed to edit file: % %", editor_str, edit_file);
		return;
	}
	while true {
		good, result := get_process_result(*process_edit);
		if !(good && result.type == .STILL_RUNNING) {
			break;
		}
		sleep_milliseconds(1000/30);
	}

	// ** save the file
	editted_jlfile_raw := read_entire_file(edit_file,,temp);
	file_delete(edit_file); // delete the temporary edit file

	editted_jlfile := jlfile_parse(editted_jlfile_raw);
	defer jlfile_release(*editted_jlfile);

	editted_sha := sha256(editted_jlfile_raw);
	for 0..31 {
		if before_sha[it] != editted_sha[it] break;
		if it == 31 {
			print("Didn't change anything.");
			exit(0);
		}
	}

	info.editted = editted_jlfile.records.count;

	if info.editted == 0 && info.loaded == 0 {
		log("Found 0 record, exit without saving...");
	} else {
		sb : String_Builder;
		init_string_builder(*sb); defer free_buffers(*sb);

		// Records with a special time tag (e.g. `[now]`) get the time at which
		// editing is finished.
		save_time_str := jlfile_time_to_string(to_calendar(current_time_consensus(), .LOCAL));

		for * jlfile.records {
			if !runinfo.create_mode && !it.exclude continue;
			append(*sb, it.content);
			append(*sb, "\n");
		}
		for * editted_jlfile.records {
			if #complete it.special_timetag == {
				case .none;
					append(*sb, it.content);
				case .now;
					tag_text := tprint("[%]", it.special_timetag);
					append(*sb, save_time_str);
					append(*sb, slice(it.content, tag_text.count, it.content.count-tag_text.count));
			}
			append(*sb, "\n");
		}
		content := builder_to_string(*sb); defer free(content);

		backup_current_file(runinfo.target_file);
		if runinfo.file_is_encrypted {
			encrypted, encrypt_ok := jl_encrypt(xx content, runinfo.password_sha256);
			if !encrypt_ok {
				log_error("Encryption failed, the file was not written.");
				return;
			}
			defer array_free(encrypted);

			if !write_file_atomically(runinfo.target_file, cast(string)encrypted) {
				log_error("Failed to write '%'.", runinfo.target_file);
				return;
			}

			#if DEBUG {
				if runinfo.enc_version != .v2 {
					log("Encryption upgraded to AES-256-GCM.");
				}
			}
		} else {
			if !write_file_atomically(runinfo.target_file, content) {
				log_error("Failed to write '%'.", runinfo.target_file);
				return;
			}
		}

		deleted := info.loaded-info.editted;
		log("Load %/% records, save % records.%", info.loaded, info.all, info.editted,
			ifx deleted>1 then tprint(" % records are deleted.", deleted) else (ifx deleted>0 then " 1 record is deleted." else "")
		);
	}
}

operation_print :: () {
	for < matched_records {
		time    := slice(it.content, 0, 24);
		content := slice(it.content, 24, it.content.count-24);
		print("\e[33m%\e[39m%\n", time, content);
	}
}

operation_list_tags :: () {
	next_tags :: (line: *string, tag: *string) -> bool {
		if line.count <= 0 return false;
		open_at := -1;
		for s, i :line.* {
			if open_at > -1 {
				complete := false;
				if (s >= "a" && s <= "z") || (i > open_at && (s >= "0" && s <= "9" || s == "_")) {
					if i == line.count-1 {
						defer line.* = slice(line.*, line.count-1, 0);
						tag.* = slice(line.*, open_at, line.count - open_at);
						return true;
					}
				} else if s == " " || s == "\t" || s == "@" {
					defer line.* = slice(line.*, i, line.count-1);
					tag.* = slice(line.*, open_at, i - open_at);
					return true;
				}
			} else {
				if s == "@" {
					open_at = i;
				}
			}
		}
		return false;
	}

	#import "Hash_Table";
	table : Table(string, int);
	defer deinit(*table);

	longest_tag_length : int;
	for matched_records {
		_, title, _ := split_from_left(it.content, #char "\n");
		tag : string;
		while next_tags(*title, *tag) {
			count, added := find_or_add(*table, tag);
			count.* += 1;
			if added {
				longest_tag_length = max(tag.count, longest_tag_length);
			}
		}
	}
	print("Tags:\n");
	spaces :: "                                              ";

	TagInfo :: struct { tag: string; count: int; }
	tag_infos := NewArray(table.count, TagInfo);
	defer array_free(tag_infos);
	tag_infos.count = 0;
	for table {
		tag_infos.count += 1;
		tag_infos[tag_infos.count-1] = .{it_index, it};
	}
	quick_sort(tag_infos, (a: TagInfo, b: TagInfo) -> int {
		if a.count > b.count return -1;
		if a.count < b.count return  1;
		return 0;
	});
	for tag_infos {
		spacing := slice(spaces, 0, min(spaces.count, longest_tag_length+1-it.tag.count));
		print("%", it.tag);
		print("%: %\n", spacing, it.count);
	}
}

operation_decrypt :: () {
	using runinfo;
	filecontent, read_ok := read_entire_file(target_file);
	if !read_ok {
		print("Failed to read target file: %.", target_file);
		return;
	}
	if !is_data_jl_encrypted(xx filecontent) {
		print("File is plaintext, you don't need to decrypt.\n");
		return;
	}
	
	key_ok, credential_found := try_get_stored_key(target_file, *password_sha256);
	if !key_ok {
		if credential_found {
			print_stored_key_error(true);
			return;
		}
		print("Password:");
		password_sha256 = sha256(read_pswd(allocator=temp));
	}

	decrypted_data, dec_ok, _, dec_error := jl_decrypt(xx filecontent, password_sha256);
	defer array_free(decrypted_data);
	if !dec_ok {
		if print_encryption_error(dec_error) return;
		if key_ok {
			print_stored_key_error(credential_found);
		} else {
			print("Wrong password, or the file is damaged.\n");
		}
		return;
	}

	backup_current_file(target_file);
	if !write_file_atomically(target_file, cast(string)decrypted_data) {
		log_error("Failed to write '%'.", target_file);
		return;
	}
	print("Plain text jl file saved to %.\n", target_file);

	if delete_stored_key(get_key_target(target_file)) {
		print("Stored key deleted.\n");
	}
}

operation_save_key :: () {
	using runinfo;
	filecontent, read_ok := read_entire_file(target_file);
	if !read_ok {
		print("Failed to read target file: %.", target_file);
		return;
	}
	defer free(filecontent);

	if !is_data_jl_encrypted(xx filecontent) {
		print("File is plaintext, there is no password to save.\n");
		return;
	}

	print("Password:");
	key := sha256(read_pswd(allocator=temp));

	decrypted_data, dec_ok, _, dec_error := jl_decrypt(xx filecontent, key);
	if !dec_ok {
		if !print_encryption_error(dec_error) print("Wrong password, or the file is damaged.\n");
		return;
	}
	array_free(decrypted_data);

	if save_stored_key(get_key_target(target_file), key) {
		print("Key saved.\n");
	} else {
		print("Failed to save the key.\n");
	}
}

operation_encrypt :: (save_key: bool) {
	using runinfo;
	filecontent, read_ok := read_entire_file(target_file);
	if !read_ok {
		print("Failed to read target file: %.", target_file);
		return;
	}
	if is_data_jl_encrypted(xx filecontent) {
		print(#string DONE
File is already encrypted, if you want to change the password, you 
can --decrypt it first, then encrypt again.
DONE);
		return;
	}

	print("Password:");
	password := read_pswd(allocator=temp);
	password_sha256 = sha256(password);
	print("Repeat password:");
	repeat := read_pswd(allocator=temp);
	if password != repeat {
		print("Please input the same password!\n");
	} else {
		encrypted_data, encrypt_ok := jl_encrypt(xx filecontent, password_sha256);
		if !encrypt_ok {
			log_error("Encryption failed.");
			return;
		}
		defer array_free(encrypted_data);

		backup_current_file(target_file);
		if !write_file_atomically(target_file, cast(string)encrypted_data) {
			log_error("Failed to write '%'.", target_file);
			return;
		}
		print("Encrypted jl file saved to %.\n", target_file);
		if save_key {
			if save_stored_key(get_key_target(target_file), password_sha256) {
				print("Key saved.\n");
			} else {
				print("Failed to save the key.\n");
			}
		}
	}
}

operation_check_password :: () {
	using runinfo;
	filecontent, read_ok := read_entire_file(target_file);
	if !read_ok {
		print("Failed to read target file: %.", target_file);
		return;
	}
	if !is_data_jl_encrypted(xx filecontent) {
		print("File is plaintext, no password.\n");
		return;
	}
	
	stored_key: [32]u8;
	stored_ok, credential_found := try_get_stored_key(target_file, *stored_key);
	if stored_ok {
		print("Password:");
		input_key := sha256(read_pswd(allocator=temp));
		correct := true;
		for 0..31 {
			if stored_key[it] != input_key[it] {
				correct = false;
				break;
			}
		}
		if correct {
			print("Password correct!\n");
		} else {
			print("\e[35mPassword incorrect!\e[39m\n");
		}
	} else {
		if credential_found {
			print_stored_key_error(true);
			return;
		}
		print("Password is not stored, no need to check.");
		return;
	}
}

file_exists :: (path: string) -> bool {
	f, ok := file_open(path); defer file_close(*f);
	return ok;
}

// Writes `data` to `path` without ever leaving a half-written jl file behind:
// the new content goes to a temporary file next to it, which then replaces the
// original in one rename. A crash in the middle keeps the old file intact.
write_file_atomically :: (path: string, data: string) -> bool {
	push_allocator(temp);
	temporary := tprint("%.tmp", path);

	if !write_entire_file(temporary, data) {
		file_delete(temporary);
		return false;
	}
	if !replace_file(temporary, path) {
		file_delete(temporary);
		return false;
	}
	return true;
}

replace_file :: (from: string, to: string) -> bool {
	#if OS == .WINDOWS {
		wide_from, from_ok, _ := utf8_to_wide(from);
		if !from_ok return false;
		wide_to, to_ok, _ := utf8_to_wide(to);
		if !to_ok return false;
		return MoveFileExW(wide_from, wide_to, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
	} else {
		// rename(2) replaces the target atomically.
		return file_move(from, to);
	}
}

#if OS == .WINDOWS {
	#import "Windows_Utf8";

	kernel32 :: #library,system "kernel32";

	MOVEFILE_REPLACE_EXISTING :: 0x1;
	MOVEFILE_WRITE_THROUGH    :: 0x8;

	MoveFileExW :: (existing_file: *u16, new_file: *u16, flags: u32) -> s32 #foreign kernel32;
}

get_key_target :: (target_file: string) -> string {
	absolute, ok := get_absolute_path(target_file);
	if !ok absolute = target_file;
	return tprint("jl:%", absolute);
}

try_get_stored_key :: (target_file: string, outkey: *[32]u8) -> (ok: bool, credential_found: bool) {
	loaded, found := load_stored_key(get_key_target(target_file), outkey);
	return loaded, found;
}

print_stored_key_error :: (from_credential_manager: bool) {
	#if OS == .WINDOWS {
		if from_credential_manager {
			print(#string DONE
The password saved in Windows Credential Manager is incorrect.
Run `jl --save-key` to save a valid password again.
Do not edit the saved password manually in Credential Manager: jl stores a key hash there, not the plaintext password.
DONE);
			return;
		}
	}
	print("The saved password is incorrect. Run `jl --save-key` to save a valid password again.\n");
}

// Prints a message for decryption failures that are not about the password, and
// returns whether it did. A tag mismatch is left to the caller, because it can
// mean either a wrong password or a damaged file.
print_encryption_error :: (error: Enc_Error) -> bool {
	if error == .unsupported {
		print(#string DONE
This jl file was written with an encryption format this build does not
understand. Update jl to open it.
DONE);
		return true;
	}
	if error == .malformed {
		print("This jl file looks damaged: the encryption header is inconsistent.\n");
		return true;
	}
	return false;
}

sha256 :: (str: string) -> [32]u8 {
	key: [32]u8;
	SHA256(str.data, xx str.count, *key[0]);
	return key;
}

#import,dir "modules/openssl";
#import "File";
#import "Basic";
#import "Sort";
#import "Process";

#if OS == .WINDOWS {
	Windows :: #import "Windows";
	getenv :: Windows.getenv;
}


HELP_STRING :: #string DONE
Hello, `jl` is a lightweight journaling tool inspired by `jrnl`.

Before using `jl`, make sure you have:
1. `JLEDITOR` or `EDITOR` in environment.
2. `JLDEFAULTFILE` in environment, specifying the file path.

Filter records by tags:
- jl @idea      # Search for records tagged with @idea in the title line.
- jl @idea @jai # For @idea "and" @jai, "or" is not supported now.

Filter records by date:
- jl 7d         # Match records from 7 days ago to today.
- jl 2d:+6w     # Match records from 2 days ago to 6 weeks later.
- jl -today|-t  # Match records in today.
- jl -recent|-r # Match records from 3 days ago to 3 days later.

And operations you have:
- jl --edit|--e  # This is the default operation.
- jl --print|--p # Just print all the content.
- jl --tags|--t  # Print all the tags contained.
- jl             # Create a new record.

Encryption:
- jl --encrypt          # To encrypt current jl file.
- jl --encrypt-save-key # To encrypt and save the key.
- jl --save-key         # Save the key of the current encrypted jl file.
- jl --decrypt          # Decrypt the encrypted jl file and delete the saved key.
- jl --check            # To make sure you are still remembering the correct password.

Informations:
- jl --version   # Print the version of jl.
- jl --help      # Print this help document.
DONE

read_pswd :: #bake_arguments read_stdin(invisible=true);

#run {
	#if false {
		// ** test date stuff
		total_days(.{2025, 11, 3});
		now := to_calendar(current_time_consensus(), .LOCAL);
		today := Date.{ now.year, now.month_starting_at_0, now.day_of_month_starting_at_0 };
		print("Today: %\n", today);
		print("Yesterday: %\n", date_offset(today, -1));
		print("11d before: %\n", date_offset(today, -11));
		print("12d before: %\n", date_offset(today, -12));
		print("1w before: %\n", date_offset(today, -7));
	}

	#import "Compiler";
	bo := get_build_options();
	debug := bo.null_pointer_check; // Check if you passed a `-release` when build.
	print("===\n");
	print("Building...\n");
	if debug {
		add_build_string("DEBUG :: true;", -1);
		print("Build the program in DEBUG mode.\n");
	} else {
		add_build_string("DEBUG :: false;", -1);
	}
	print("===\n");
}
