# Reads a shell command and prints the first agreement flag it gives to pool, or nothing.
# Quotes, substitutions, here-documents and comments are read as the shell reads them, so a quoted text that only names a flag is not one.

function is_flag(word) { return word ~ /^(\$\{.*[-+=])?--(yes|accept-upload|accept-license|ask-again)(=|$)/ }

function ask(text) {
  match(text, /--(yes|accept-upload|accept-license|ask-again)/)
  print substr(text, RSTART, RLENGTH)
  exit
}

# These run a text they are given, so that text counts as code.
function runner_of(word) {
  if (word ~ /^(.*\/)?((ba|z|da|k|c|tc|fi)?sh|eval|source|ssh|su|watch|trap|tmux|screen|parallel|expect|osascript)$/) return "shell"
  return word ~ /^(.*\/)?(perl|ruby|node|bun|php|python[0-9.]*)$/ ? "script" : ""
}

# Collected in pieces: awk copies a string each time it grows.
function add(text) {
  piece = piece text; in_word = 1
  if (++pieces == 256) { word = word piece; piece = ""; pieces = 0 }
}

function end_word(    parts, count, k, value) {
  if (!in_word) return
  word = word piece; piece = ""; pieces = 0
  if (is_flag(word) && (has_pool || unnamed)) ask(word)
  if ((has_pool || unnamed) && word ~ /\$/) takes_variable = 1
  if (in_array && is_flag(word)) held = word
  if (word ~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/) {
    value = word
    sub(/^[^=]*=/, "", value)
    count = split(value, parts, /[ \t\n]+/)
    for (k = 1; k <= count; k++) if (is_flag(parts[k])) held = parts[k]
  } else if (!named && word !~ /^(do|then|else|if|elif|while|until|!|time|env|sudo|xargs|timeout|nohup|nice|exec|command|-.*|[0-9.]+[smhd]?)$/) {
    named = 1
    # The program's name is in a variable or comes from a command; the caller has seen "pool" in the text.
    if (word ~ /\$[^\/]*$/) unnamed = 1
  }
  if (!has_pool) {
    if (word ~ /(^|\/)[Pp][Oo][Oo][Ll]$/) has_pool = 1
    else if (word ~ /(^|\/)env$/) has_env = 1
    else if (has_env && word ~ /^(-S|--split-string)/) runner = "shell"
    else if (runner != "shell" && runner_of(word) != "") runner = runner_of(word)
  }
  pipeline = pipeline " " word
  word = ""; in_word = 0
}

function end_command() {
  end_word()
  has_pool = 0; has_env = 0; named = 0; unnamed = 0
}

function end_pipeline(    code) {
  end_command()
  # A script that only edits text can name the flag; one that runs pool has to start a program.
  if (runner == "shell" || (runner == "script" && pipeline ~ /subprocess|system|popen|exec|spawn|\$`/)) {
    code = tolower(pipeline)
    if (match(code, /(^|[^a-z0-9_-])pool[^a-z0-9_.-]([^;&|\n]|\\\n|>&|\$\([^)]*\))*--(yes|accept-upload|accept-license|ask-again)([^a-z0-9-]|$)/))
      ask(substr(code, RSTART, RLENGTH))
  }
  pipeline = ""; runner = ""
}

function reset() {
  quote = ""; word = ""; piece = ""; pieces = 0; in_word = 0; in_array = 0
  has_pool = 0; has_env = 0; named = 0; unnamed = 0; pipeline = ""; runner = ""
}

function open_code(closer) {
  depth++
  s_closer[depth] = closer; s_quote[depth] = quote; s_quote_at[depth] = quote_at
  s_word[depth] = word piece; s_in_word[depth] = in_word; s_array[depth] = in_array
  s_pool[depth] = has_pool; s_env[depth] = has_env; s_named[depth] = named; s_unnamed[depth] = unnamed
  s_pipeline[depth] = pipeline; s_runner[depth] = runner
  reset()
}

function close_code() {
  end_pipeline()
  quote = s_quote[depth]; quote_at = s_quote_at[depth]
  word = s_word[depth]; in_word = s_in_word[depth]; in_array = s_array[depth]
  has_pool = s_pool[depth]; has_env = s_env[depth]; named = s_named[depth]; unnamed = s_unnamed[depth]
  pipeline = s_pipeline[depth]; runner = s_runner[depth]
  depth--
}

# Skips the here-document `<<` at `at` opens, keeping its text as one the command was given. Returns where the delimiter ends.
function here_document(at,    i, tabs, mark, q, line_end, start, from, line) {
  i = at + 2
  if (c[i] == "-") { tabs = 1; i++ }
  while (c[i] == " " || c[i] == "\t") i++
  for (; i <= size && (q != "" || c[i] !~ /[ \t\n;&|<>()]/); i++) {
    if (q != "" && c[i] == q) q = ""
    else if (q == "" && (c[i] == "\"" || c[i] == "\047")) q = c[i]
    else if (c[i] != "\\") mark = mark c[i]
  }
  if (mark == "" || mark in unended) return at + 1
  for (line_end = i; line_end <= size && c[line_end] != "\n"; line_end++);
  start = (line_end in after) ? after[line_end] : line_end
  line = ""; q = 0
  for (from = start + 1; from <= size; from++) {
    if (c[from] != "\n") {
      if (!(tabs && line == "" && c[from] == "\t") && q++ <= length(mark)) line = line c[from]
      continue
    }
    if (line == mark) {
      after[line_end] = from
      pipeline = pipeline " " substr(command, start + 1, from - start - 1)
      return i - 1
    }
    line = ""; q = 0
  }
  unended[mark] = 1
  return at + 1
}

function scan(i,    ch, next_ch) {
  depth = 0
  reset()
  for (; i <= size; i++) {
    ch = c[i]; next_ch = c[i + 1]
    if (quote == "\047" || quote == "$") {
      if (ch == "\047") quote = ""
      else if (quote == "$" && ch == "\\") { add(next_ch); i++ }
      else add(ch)
    }
    else if (ch == "\\") {
      if (next_ch != "\n") add((quote == "" || next_ch ~ /[$`"\\]/) ? next_ch : ch next_ch)
      i++
    }
    else if (ch == "$" && quote == "" && next_ch == "\"") continue
    else if (ch == "$" && quote == "" && next_ch == "\047") { quote = "$"; quote_at = ++i; in_word = 1 }
    else if (ch == "$") {
      add(ch)
      if (next_ch == "(") { open_code(")"); i++ }
      else if (next_ch == "{") { add(next_ch); i++ }
    }
    else if (ch == "`") {
      if (depth && s_closer[depth] == "`") close_code()
      else { add("$"); open_code("`") }
    }
    else if (quote == "\"") { if (ch == "\"") quote = ""; else add(ch) }
    else if (ch == "\"" || ch == "\047") { quote = ch; quote_at = i; in_word = 1 }
    else if (ch ~ /[ \t{}>]/) end_word()
    else if (ch == "<") {
      end_word()
      if (next_ch == "<" && c[i + 2] == "<") i += 2
      else if (next_ch == "<") i = here_document(i)
    }
    else if (ch == "#" && c[i - 1] ~ /^[ \t\n;&|()]?$/) { while (i < size && c[i + 1] != "\n") i++ }
    else if (ch == "(") {
      next_ch = c[i - 1]
      end_word(); open_code(")")
      in_array = next_ch == "="
    }
    else if (ch == ")") { if (depth && s_closer[depth] == ")") close_code(); else end_pipeline() }
    else if ((ch == "&" || ch == "|") && (c[i - 1] ~ /[<>]/ || ch next_ch == "&>")) end_word()
    else if (ch == "|" && next_ch != "|" && c[i - 1] != "|") end_command()
    else if (ch ~ /[;&|\n]/) {
      if (i in after) i = after[i]
      end_pipeline()
    }
    else add(ch)
  }
  # A quote nothing closes is an apostrophe: what follows it is read again.
  i = quote == "" ? 0 : quote_at
  while (depth) close_code()
  end_pipeline()
  if (i) scan(i + 1)
}

{ command = command $0 "\n" }

END {
  size = split(command, c, "")
  scan(1)
  if (takes_variable && held != "") ask(held)
}
