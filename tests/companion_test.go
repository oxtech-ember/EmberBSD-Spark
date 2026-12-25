package probe

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type companionModel struct {
	t        *testing.T
	requests []map[string]any
	replies  []string
	status   int
	audio    []byte
	speech   map[string]any
	voice    map[string]any
	language string // of SPARK_LANGUAGE
	stream   []string
	spoken   map[string]any
}

func (m *companionModel) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("Authorization") != "Bearer device-secret" {
		w.WriteHeader(401)
		return
	}
	if r.URL.Path == "/v1/stt" {
		reader, err := r.MultipartReader()
		if err != nil {
			m.t.Error(err)
			return
		}
		var names []string
		for {
			part, err := reader.NextPart()
			if err == io.EOF {
				break
			}
			if err != nil {
				m.t.Error(err)
				return
			}
			body, _ := io.ReadAll(part)
			names = append(names, part.FormName()+"="+string(body[:min(len(body), 8)]))
			if part.FormName() == "file" {
				m.audio = body
			}
		}
		if got := strings.Join(names[:4], " "); got != "language=ru format=true audio_format=mulaw sample_rate=16000" {
			m.t.Error("speech fields:", got)
		}
		if len(names) != 5 {
			m.t.Error("the file is not the last field:", len(names))
		}
		io.WriteString(w, `{"text":" Как батарея?\n","language":"ru","duration":1}`)
		return
	}
	if r.URL.Path == "/v1/audio/transcriptions" {
		if err := r.ParseMultipartForm(1 << 20); err != nil {
			m.t.Error(err)
			return
		}
		if m.speech["alias"] == "missing" {
			w.WriteHeader(404)
			return
		}
		if r.FormValue("model") != "whisper" || r.FormValue("language") != m.language {
			m.t.Error("speech form:", r.Form)
		}
		file, header, err := r.FormFile("file")
		if err != nil || header.Filename != "speech.wav" {
			m.t.Error("speech file:", err)
			return
		}
		m.audio, _ = io.ReadAll(file)
		io.WriteString(w, `{"text":"Как батарея?"}`)
		return
	}
	if r.URL.Path == "/v1/chat/completions" {
		if err := json.NewDecoder(r.Body).Decode(&m.spoken); err != nil {
			m.t.Error(err)
		}
		if len(m.stream) == 0 {
			w.WriteHeader(404)
			return
		}
		for _, part := range m.stream {
			io.WriteString(w, part)
			w.(http.Flusher).Flush()
			time.Sleep(time.Millisecond)
		}
		return
	}
	if r.URL.Path != "/v1/responses" {
		m.t.Error("unexpected request", r.URL.Path)
	}
	if m.status != 0 {
		w.WriteHeader(m.status)
		message := "private detail"
		if m.status == 400 {
			message = "Incorrect API key provided."
		}
		io.WriteString(w, `{"error":"`+message+`"}`)
		return
	}
	var request map[string]any
	if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
		m.t.Error(err)
	}
	m.requests = append(m.requests, request)
	if len(m.replies) == 0 {
		m.t.Error("too many model requests")
		return
	}
	io.WriteString(w, m.replies[0])
	m.replies = m.replies[1:]
}

func call(id, name, args string) string {
	value, _ := json.Marshal(args)
	return `{"type":"function_call","status":"completed","call_id":"` + id + `","name":"` + name + `","arguments":` + string(value) + `}`
}

func modelReply(items ...string) string {
	return `{"status":"completed","output":[` + strings.Join(items, ",") + `],"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}`
}

func modelText(text string) string {
	value, _ := json.Marshal(text)
	return `{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":` + string(value) + `}]}`
}

func runCompanion(t *testing.T, m *companionModel, directory, key, input string, args ...string) (string, error) {
	t.Helper()
	server := httptest.NewServer(m)
	defer server.Close()
	config := map[string]any{
		"roleFile":  "role.md",
		"model":     map[string]any{"baseUrl": server.URL, "keyEnv": "TEST_KEY", "alias": "test"},
		"limits":    map[string]any{"maxTurns": 3},
		"transport": map[string]any{"timeoutMs": 5000},
		"companion": map[string]any{
			"language": "ru",
			"history":  filepath.Join(directory, "history.json"),
			"readings": []any{map[string]any{"name": "network", "title": "Network", "description": "Network state.",
				"argv": []string{"/bin/echo", "state=up address=02:00:5e:00:53:01 ip=192.0.2.7. fe80::1%en0 at 10:20:30 version=1.2.3"}},
				map[string]any{"name": "log", "title": "Log", "description": "Log.", "last": 1, "keep": []string{"^b"}, "drop": []string{"secret"},
					"argv": []string{"/bin/sh", "-c", "i=0; while [ $i -lt 9000 ]; do echo a$i; i=$((i+1)); done; echo b1; echo b2; echo b secret; echo a"}}},
			"settings": []any{map[string]any{"name": "volume", "description": "Volume.", "minimum": 0, "maximum": 100}},
		},
	}
	if m.speech != nil {
		config["speech"] = m.speech
	}
	if m.voice != nil {
		config["voice"] = m.voice
	}
	data, _ := json.Marshal(config)
	if err := os.WriteFile(filepath.Join(directory, "agent.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(directory, "role.md"), []byte("You are Spark."), 0600)
	root, _ := filepath.Abs("..")
	command := exec.Command(filepath.Join(root, "build/agent-lua"),
		append([]string{filepath.Join(root, "examples/companion.lua"), filepath.Join(directory, "agent.json")}, args...)...)
	path := os.Getenv("LUA_PATH")
	if path == "" {
		path = "/usr/local/share/lua/5.5/?.lua;;"
	}
	command.Env = append(os.Environ(), "LUA_PATH="+root+"/lua/?.lua;"+path, "TEST_KEY="+key, "SPARK_ROLE_NOTE=Humor: 40 of 100.", "SPARK_ALOUD=1")
	command.Stdin = strings.NewReader(input)
	command.WaitDelay = time.Second
	var stderr bytes.Buffer
	command.Stderr = &stderr
	output, err := command.Output()
	if stderr.Len() != 0 {
		t.Log(stderr.String())
	}
	return string(output), err
}

func TestCompanionReadsTheDevice(t *testing.T) {
	directory := t.TempDir()
	m := &companionModel{t: t, replies: []string{
		modelReply(`{"type":"reasoning","encrypted_content":"x"}`, call("1", "network", "{}"), call("2", "log", "{}"),
			call("3", "state", "{}"), call("4", "set_volume", `{"value":30}`), call("5", "set_volume", `{"value":300}`)),
		modelReply(modelText("Всё\nхорошо.\t")),
		modelReply(modelText("Потому что.")),
	}}
	output, err := runCompanion(t, m, directory, "device-secret", "Как ты?\nno\n", "text")
	if err != nil {
		t.Fatal(err, output)
	}
	if want := "read\tnetwork\tNetwork\nread\tlog\tLog\nread\tstate\tstate\nset\tvolume\t30\nanswer\tВсё хорошо.\n"; output != want {
		t.Fatalf("events:\n%s", output)
	}
	second := m.requests[1]["input"].([]any)
	results := map[string]string{}
	for _, item := range second {
		if entry := item.(map[string]any); entry["type"] == "function_call_output" {
			results[entry["call_id"].(string)] = entry["output"].(string)
		}
	}
	if results["1"] != "state=up address=[address] ip=[address]. [address]%en0 at 10:20:30 version=1.2.3" {
		t.Error("network reading:", results["1"])
	}
	if results["2"] != "b2" || !strings.Contains(results["3"], "load1") ||
		!strings.Contains(results["4"], "does not permit") || !strings.Contains(results["5"], "out of range") {
		t.Error("results:", results)
	}
	if role := second[0].(map[string]any)["content"]; role != "You are Spark.\nHumor: 40 of 100." {
		t.Error("role:", role)
	}
	if _, err := runCompanion(t, m, directory, "device-secret", "Почему?\n", "text"); err != nil {
		t.Fatal(err)
	}
	if input := m.requests[2]["input"].([]any); len(input) != 4 || input[1].(map[string]any)["content"] != "Как ты?" {
		t.Error("the history is missing:", input)
	}
}

func TestCompanionTurnLimitAndSpeech(t *testing.T) {
	directory := t.TempDir()
	audio := bytes.Repeat([]byte("\r\n--spark-\x00\xff"), 9001)
	file := filepath.Join(directory, "speech.raw")
	os.WriteFile(file, audio, 0600)
	loop := modelReply(call("1", "log", "{}"))
	m := &companionModel{t: t, replies: []string{loop, loop, modelReply(modelText("Хватит."))}}
	output, err := runCompanion(t, m, directory, "device-secret", "", "mulaw", "16000", file)
	if err != nil {
		t.Fatal(err, output)
	}
	if !strings.HasPrefix(output, "heard\tКак батарея?\nread\tlog\tLog\n") || !strings.HasSuffix(output, "answer\tХватит.\n") {
		t.Fatalf("events:\n%s", output)
	}
	if !bytes.Equal(m.audio, audio) {
		t.Error("the recording changed:", len(m.audio), len(audio))
	}
	if m.requests[2]["tools"] != nil {
		t.Error("the last turn has tools")
	}
	m = &companionModel{t: t, replies: []string{loop, loop, loop}}
	if output, err = runCompanion(t, m, directory, "device-secret", "Как ты?\n", "text"); err == nil ||
		!strings.HasSuffix(output, "\nfailed\tmodel\n") {
		t.Errorf("no answer: %q", output)
	}
	m = &companionModel{t: t, replies: []string{modelReply(modelText(strings.Repeat("я", 5000)))}}
	output, err = runCompanion(t, m, directory, "device-secret", "Как ты?\n", "text")
	if err != nil || output != "answer\t"+strings.Repeat("я", 900)+"…\n" {
		t.Errorf("long answer: %d bytes", len(output))
	}
}

func TestCompanionFailures(t *testing.T) {
	for _, test := range []struct {
		key    string
		status int
		reason string
	}{{"wrong", 0, "key"}, {"device-secret", 400, "key"}, {"device-secret", 429, "limit"}, {"device-secret", 500, "model"}} {
		m := &companionModel{t: t, status: test.status}
		output, err := runCompanion(t, m, t.TempDir(), test.key, "Как ты?\n", "text")
		if err == nil || output != "failed\t"+test.reason+"\n" {
			t.Errorf("%s: %q", test.reason, output)
		}
	}
}

func TestCompanionOpenAISpeech(t *testing.T) {
	directory := t.TempDir()
	file := filepath.Join(directory, "speech.raw")
	audio := bytes.Repeat([]byte{0xff, 0x7f, 0x80, 0x00, 0xf0}, 2001)
	os.WriteFile(file, audio, 0600)
	m := &companionModel{t: t, language: "ru", speech: map[string]any{"api": "openai", "alias": "whisper"},
		replies: []string{modelReply(modelText("Да."))}}
	output, err := runCompanion(t, m, directory, "device-secret", "", "mulaw", "16000", file)
	if err != nil || output != "heard\tКак батарея?\nanswer\tДа.\n" {
		t.Fatal(err, output)
	}
	if len(m.audio) != 44+2*len(audio) || string(m.audio[:4]) != "RIFF" || string(m.audio[36:40]) != "data" {
		t.Fatal("wave file:", len(m.audio))
	}
	// Reference values of ITU-T G.711.
	want := []byte{0, 0, 0, 0, 0x7c, 0x7d, 0x84, 0x82, 120, 0}
	if got := m.audio[44:54]; !bytes.Equal(got, want) || !bytes.Equal(m.audio[len(m.audio)-10:], want) {
		t.Error("samples:", got)
	}
	// The interface selects a language. Russian words for numbers are wrong then.
	m.language, m.replies = "zh", []string{modelReply(modelText("2 V。"))}
	m.voice = map[string]any{"alias": "voice", "numbers": "ru", "player": []string{"/bin/cat"}}
	t.Setenv("SPARK_LANGUAGE", "zh")
	output, err = runCompanion(t, m, directory, "device-secret", "", "mulaw", "16000", file)
	if err != nil || output != "heard\tКак батарея?\nanswer\t2 V。\nmute\n" {
		t.Fatal(err, output)
	}
	if text := m.spoken["messages"].([]any)[0].(map[string]any)["content"]; text != "2 V。" {
		t.Error("spoken text:", text)
	}
	m.speech["alias"] = "missing"
	output, _ = runCompanion(t, m, directory, "device-secret", "", "mulaw", "16000", file)
	if output != "failed\tvoice\n" {
		t.Errorf("no speech model: %q", output)
	}
}

func TestCompanionPhoto(t *testing.T) {
	directory := t.TempDir()
	photo := filepath.Join(directory, "photo.jpg")
	picture := append([]byte{0xff, 0xd8, 0xff, 0xe0}, bytes.Repeat([]byte{0, 1, 0xff}, 60000)...)
	os.WriteFile(photo, picture, 0600)
	m := &companionModel{t: t, replies: []string{modelReply(call("1", "log", "{}")), modelReply(modelText("Разъём.")),
		modelReply(modelText("Да."))}}
	output, err := runCompanion(t, m, directory, "device-secret", "Что это?\n", "text", photo)
	if err != nil || !strings.HasSuffix(output, "answer\tРазъём.\n") {
		t.Fatal(err, output)
	}
	want := "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(picture)
	for i := range 2 {
		content := m.requests[i]["input"].([]any)[1].(map[string]any)["content"].([]any)
		if content[0].(map[string]any)["text"] != "Что это?" || content[1].(map[string]any)["image_url"] != want {
			t.Error("the photo is not in request", i)
		}
	}
	if _, err = runCompanion(t, m, directory, "device-secret", "Точно?\n", "text"); err != nil {
		t.Fatal(err)
	}
	if past := m.requests[2]["input"].([]any)[1].(map[string]any)["content"]; past != "Что это? [with a photo]" {
		t.Error("history:", past)
	}
	os.WriteFile(photo, []byte("text"), 0600)
	for _, path := range []string{photo, photo + ".missing"} {
		if output, _ = runCompanion(t, m, directory, "device-secret", "Что это?\n", "text", path); output != "failed\tphoto\n" {
			t.Errorf("wrong file: %q", output)
		}
	}
}

// The player decodes the sound, and its end is the end of the speech.
func TestCompanionEncodedSpeech(t *testing.T) {
	directory := t.TempDir()
	file := filepath.Join(directory, "sound")
	stream := "data: {\"data\":\"AAEC\\/w==\"}\n\ndata: {\"data\":\"\"}\n\ndata: {\"data\": \"" + strings.Repeat("Ab+/", 3000) + "\"}\n\n"
	want := "AAEC\\/w==\n\n" + strings.Repeat("Ab+/", 3000) + "\n\n"
	script := "echo {rate} > " + file + ".rate; while IFS= read -r l; do [ \"$l\" = . ] && break; printf '%s\\n' \"$l\"; done > " + file + "; sleep 0.3; "
	for _, test := range []struct {
		name, stream, exit, output string
		part                       int
	}{{"whole", stream, "exit 0", "answer\tДа, 2 В.\nspeak\n", 1 << 20}, {"parts", stream, "exit 0", "answer\tДа, 2 В.\nspeak\n", 5},
		{"failed", stream, "exit 1", "answer\tДа, 2 В.\nspeak\nmute\n", 1 << 20},
		{"no audio", "data: [DONE]\n\n", "exit 0", "answer\tДа, 2 В.\nmute\n", 100}} {
		m := &companionModel{t: t, replies: []string{modelReply(modelText("Да, 2 В."))}, voice: map[string]any{
			"alias": "voice", "encoded": true, "numbers": "ru", "player": []string{"/bin/sh", "-c", script + test.exit}}}
		for at := 0; at < len(test.stream); at += test.part {
			m.stream = append(m.stream, test.stream[at:min(at+test.part, len(test.stream))])
		}
		start := time.Now()
		output, err := runCompanion(t, m, directory, "device-secret", "Как ты?\n", "text")
		if err != nil || output != test.output {
			t.Error(test.name, err, output)
		}
		message := m.spoken["messages"].([]any)[0].(map[string]any)
		if message["content"] != "Да, два вольта." {
			t.Error(test.name, "text:", message)
		}
		if test.name == "no audio" {
			continue
		}
		if got, _ := os.ReadFile(file); string(got) != want {
			t.Error(test.name, "lines:", len(got), len(want))
		}
		if rate, _ := os.ReadFile(file + ".rate"); string(rate) != "24000\n" {
			t.Error(test.name, "rate:", string(rate))
		}
		if took := time.Since(start); took < 300*time.Millisecond {
			t.Error(test.name, "ended after", took)
		}
	}
}

func TestRussianNumerals(t *testing.T) {
	root, _ := filepath.Abs("..")
	script := filepath.Join(t.TempDir(), "numbers.lua")
	os.WriteFile(script, []byte(`package.path = arg[1] .. "/lua/?.lua"
for line in io.lines() do print((require("numerals").russian(line))) end`), 0600)
	var input, want strings.Builder
	for _, pair := range [][2]string{
		{"Заряд 4,191 В, ток 0,000 А, −5 °C.", "Заряд четыре целых сто девяносто одна тысячная вольта, ток ноль ампер, минус пять градусов."},
		{"1,5%; 21 мин, 12 мин, 2 сек", "одна целая пять десятых процента; двадцать одна минута, двенадцать минут, две секунды"},
		{"1 718 744, 2001 КБ, 5 КБ.", "один миллион семьсот восемнадцать тысяч семьсот сорок четыре, две тысячи один килобайт, пять килобайт."},
		{"1,5 200 мА, 12:30 200", "одна целая пять десятых двести миллиампер, двенадцать тридцать двести"},
		{"24.12.2026, 12:05", "двадцать четыре двенадцать две тысячи двадцать шесть, двенадцать ноль пять"},
		{"3 Вольт, a-3, ESP32.", "три Вольт, a-три, ESP тридцать два."},
		{"Без чисел.", "Без чисел."}} {
		input.WriteString(pair[0] + "\n")
		want.WriteString(pair[1] + "\n")
	}
	command := exec.Command(filepath.Join(root, "build/agent-lua"), script, root)
	command.Stdin = strings.NewReader(input.String())
	output, err := command.CombinedOutput()
	if err != nil || string(output) != want.String() {
		t.Errorf("%v\n%s", err, output)
	}
}

func TestCompanionSaysTheAnswer(t *testing.T) {
	directory := t.TempDir()
	samples := make([]byte, 24001*2)
	for i := range samples {
		samples[i] = byte(i * 7 / 3)
	}
	// Events of odd sizes, with escaped slashes and other text around them.
	var stream strings.Builder
	stream.WriteString("data: {\"choices\":[{\"delta\":{\"content\":\"a \\\"data\\\": \\\"no\\\"\"}}]}\n\n")
	for at, size := 0, 1; at < len(samples); at, size = at+size, size*3+1 {
		data := base64.StdEncoding.EncodeToString(samples[at:min(at+size, len(samples))])
		stream.WriteString("data: {\"choices\":[{\"delta\":{\"audio\":{\"id\":\"x\",\"data\": \"" +
			strings.ReplaceAll(data, "/", "\\/") + "\"}}}]}\n\n")
	}
	stream.WriteString("data: [DONE]\n\n")
	header := []byte("RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x22\x56\x00\x00\x44\xac\x00\x00\x02\x00\x10\x00data\x00\x00\x00\x00")
	wave := "data: {\"audio\":{\"data\":\"" + base64.StdEncoding.EncodeToString(append(header, samples...)) + "\"}}\n\n"
	for _, test := range []struct {
		name, stream, rate string
		part               int
	}{{"samples", stream.String(), "48000", 1000}, {"small parts", stream.String(), "48000", 7}, {"wave", wave, "22050", 3000}} {
		file := filepath.Join(directory, "sound")
		m := &companionModel{t: t, replies: []string{modelReply(modelText("Заряд 4,18 В."))}, voice: map[string]any{
			"alias": "voice", "sampleRate": 48000, "instructions": "Read it.", "replace": [][]string{{" В([%s%p])", " вольта%1"}},
			"player": []string{"/bin/sh", "-c", "echo {rate} > " + file + ".rate; exec cat > " + file}}}
		for at := 0; at < len(test.stream); at += test.part {
			m.stream = append(m.stream, test.stream[at:min(at+test.part, len(test.stream))])
		}
		start := time.Now()
		output, err := runCompanion(t, m, directory, "device-secret", "Как ты?\n", "text")
		if err != nil || output != "answer\tЗаряд 4,18 В.\nspeak\n" {
			t.Fatal(test.name, err, output)
		}
		if got, _ := os.ReadFile(file); !bytes.Equal(got, samples) {
			t.Error(test.name, "samples:", len(got), len(samples))
		}
		if rate, _ := os.ReadFile(file + ".rate"); string(rate) != test.rate+"\n" {
			t.Error(test.name, "rate:", string(rate))
		}
		// The program must live until the player is ready.
		if took := time.Since(start); took < 500*time.Millisecond+400*time.Millisecond {
			t.Error(test.name, "ended after", took)
		}
		messages := m.spoken["messages"].([]any)
		if messages[0].(map[string]any)["content"] != "Read it." {
			t.Error(test.name, "instructions:", messages)
		}
		message := messages[1].(map[string]any)
		if message["content"] != "Заряд 4,18 вольта." || m.spoken["model"] != "voice" || m.spoken["stream"] != true {
			t.Error(test.name, "request:", m.spoken)
		}
	}
	for name, stream := range map[string][]string{"missing": nil, "no audio": {"data: [DONE]\n\n"},
		"wrong data": {"\"data\":\"!!!!\""}, "other escape": {"\"data\":\"\\u002b\\u002b\""}} {
		m := &companionModel{t: t, stream: stream, replies: []string{modelReply(modelText("Да."))},
			voice: map[string]any{"alias": "voice", "player": []string{"/bin/cat"}}}
		if output, err := runCompanion(t, m, directory, "device-secret", "Как ты?\n", "text"); err != nil ||
			output != "answer\tДа.\nmute\n" {
			t.Error(name, err, output)
		}
	}
}
