package main

import (
	"context"
	"testing"
	"time"

	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

func TestStoreTimeline(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	var changes []string
	store.changed = func(kind string, room id.RoomID) { changes = append(changes, kind) }
	room := id.RoomID("!r:" + serverName)
	friend := id.UserID("@signal_friend:" + serverName)
	start := time.UnixMilli(1_000_000)
	if err = store.CreateRoom(room, "local-signal", "Friend", "", true, start); err != nil {
		t.Fatal(err)
	}
	store.SetMember(room, friend, event.MembershipJoin, "", "")
	name := "Friend Person"
	store.SetProfile(friend, &name, nil)

	text := func(body string) *event.Content {
		return &event.Content{Parsed: &event.MessageEventContent{MsgType: event.MsgText, Body: body}}
	}
	first, _ := store.Add("", room, friend, event.EventMessage, text("hello"), start.Add(time.Second), "")
	_, _ = store.Add("", room, friend, event.EventMessage, text("there"), start.Add(2*time.Second), "")
	mine, _ := store.Add("", room, me, event.EventMessage, text("hi"), start.Add(3*time.Second), string(event.MessageStatusPending))

	r, _ := store.Room(me, room)
	if r.Unread != 2 || r.LastTS != start.Add(3*time.Second).UnixMilli() {
		t.Fatalf("unread %d, last %d", r.Unread, r.LastTS)
	}
	store.MarkRead(room, start.Add(3*time.Second).UnixMilli())
	if r, _ = store.Room(me, room); r.Unread != 0 {
		t.Fatalf("read chat still has %d unread", r.Unread)
	}

	// An edit changes the message it points at and adds nothing to the timeline.
	edit := &event.MessageEventContent{MsgType: event.MsgText, Body: "* hello!", NewContent: &event.MessageEventContent{MsgType: event.MsgText, Body: "hello!"}}
	edit.RelatesTo = (&event.RelatesTo{}).SetReplace(first)
	_, _ = store.Add("", room, friend, event.EventMessage, &event.Content{Parsed: edit}, start.Add(4*time.Second), "")
	list, _ := store.Messages(room, 10)
	if len(list) != 3 {
		t.Fatalf("%d messages, want 3", len(list))
	}
	// Scrolling back reads before the oldest message shown, with no cap on how far.
	older, _ := store.MessagesBefore(room, start.Add(3*time.Second).UnixMilli(), 1)
	if len(older) != 1 || older[0].TS != start.Add(2*time.Second).UnixMilli() {
		t.Fatalf("before the third message: %+v", older)
	}
	if none, _ := store.MessagesBefore(room, start.Add(time.Second).UnixMilli(), 10); len(none) != 0 {
		t.Fatalf("%d messages before the first", len(none))
	}
	stored, _ := store.Event(first)
	if stored.Edited == nil || stored.Edited.Body != "hello!" {
		t.Fatalf("edit not applied: %+v", stored.Edited)
	}

	// A reaction belongs to its message; taking it back removes it.
	reaction := &event.ReactionEventContent{RelatesTo: event.RelatesTo{Type: event.RelAnnotation, EventID: first, Key: "👍"}}
	_, _ = store.Add("", room, me, event.EventReaction, &event.Content{Parsed: reaction}, start.Add(5*time.Second), "")
	found, _ := store.Reaction(first, me, "👍")
	if found == nil {
		t.Fatal("reaction not found")
	}
	_, _ = store.Add("", room, me, event.EventRedaction, &event.Content{Parsed: &event.RedactionEventContent{Redacts: found.ID}}, time.Now(), "")
	if reactions, _ := store.Reactions([]id.EventID{first}); len(reactions[first]) != 0 {
		t.Fatal("reaction still there after it was taken back")
	}

	// The send status of your own message follows what the bridge reports.
	store.SetStatus(mine, string(event.MessageStatusSuccess), "")
	if stored, _ = store.Event(mine); stored.Status != string(event.MessageStatusSuccess) {
		t.Fatalf("status %q", stored.Status)
	}

	members, _ := store.Members(room)
	if len(members) != 1 || members[0].Name != "Friend Person" {
		t.Fatalf("members %+v", members)
	}
	if len(changes) == 0 {
		t.Fatal("no change was told to the live line")
	}
}

func TestGhostIDsRoundTrip(t *testing.T) {
	m := NewLocalMatrix(&Network{ID: "local-x", App: "twitter"}, nil)
	for _, user := range []string{"12345", "urn:li:fsd_profile:ABC", "Upper_Case.id"} {
		mxid := m.FormatGhostMXID(networkid.UserID(user))
		back, ok := m.ParseGhostMXID(mxid)
		if !ok || string(back) != user {
			t.Fatalf("%s -> %s -> %s", user, mxid, back)
		}
	}
	if _, ok := m.ParseGhostMXID(me); ok {
		t.Fatal("you are not a ghost")
	}
}

func TestWhoReadWhichMessage(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	store.changed = func(string, id.RoomID) {}
	room := id.RoomID("!g:" + serverName)
	anna := id.UserID("@signal_anna:" + serverName)
	bo := id.UserID("@signal_bo:" + serverName)
	store.MarkUserRead(room, anna, 1_000, 5_000)
	store.MarkUserRead(room, anna, 2_000, 9_000)
	store.MarkUserRead(room, anna, 2_000, 8_000)
	store.MarkUserRead(room, bo, 1_500, 7_000)
	reads := store.Reads(room)
	// An older message keeps the time it was first read; a later read of the same point keeps the earlier time.
	if got := ReadBy(reads, 900); got[anna] != 5_000 || got[bo] != 7_000 {
		t.Fatalf("message of 900: %v", got)
	}
	if got := ReadBy(reads, 1_800); got[anna] != 8_000 || len(got) != 1 {
		t.Fatalf("message of 1800: %v", got)
	}
	if got := ReadBy(reads, 2_500); len(got) != 0 {
		t.Fatalf("message of 2500 is read by no one yet: %v", got)
	}
	// The newest 50 reads per person are kept.
	for i := int64(0); i < 60; i++ {
		store.MarkUserRead(room, bo, 10_000+i, 20_000+i)
	}
	count := 0
	for _, read := range store.Reads(room) {
		if read.User == bo {
			count++
		}
	}
	if count != 50 {
		t.Fatalf("kept %d reads for one person", count)
	}
}

// A poll is one of the chat's messages; each vote points at it, and each person's newest vote is their choice.
func TestStorePollVotes(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	room := id.RoomID("!p:" + serverName)
	friend := id.UserID("@whatsapp_friend:" + serverName)
	start := time.UnixMilli(2_000_000)
	if err = store.CreateRoom(room, "local-whatsapp", "Group", "", false, start); err != nil {
		t.Fatal(err)
	}
	poll := &event.PollStartEventContent{PollStart: event.PollStart{Kind: "org.matrix.msc3381.poll.disclosed", MaxSelections: 1,
		Question: event.MSC1767Message{Text: "Lunch?"},
		Answers:  []event.PollOption{{ID: "a", MSC1767Message: event.MSC1767Message{Text: "Pizza"}}, {ID: "b", MSC1767Message: event.MSC1767Message{Text: "Sushi"}}}}}
	pollID, _ := store.Add("", room, friend, event.EventUnstablePollStart, &event.Content{Parsed: poll}, start.Add(time.Second), "")
	vote := func(answers ...string) *event.Content {
		return &event.Content{Parsed: &event.PollResponseEventContent{RelatesTo: event.RelatesTo{Type: event.RelReference, EventID: pollID},
			Response: event.PollResponse{Answers: answers}}}
	}
	_, _ = store.Add("", room, friend, event.EventUnstablePollResponse, vote("a"), start.Add(2*time.Second), "")
	_, _ = store.Add("", room, friend, event.EventUnstablePollResponse, vote("b"), start.Add(3*time.Second), "")

	list, _ := store.Messages(room, 10)
	if len(list) != 1 || list[0].ID != pollID {
		t.Fatalf("the poll is not among the messages: %+v", list)
	}
	if _, ok := list[0].Content.Parsed.(*event.PollStartEventContent); !ok {
		t.Fatalf("the poll reads back as %T", list[0].Content.Parsed)
	}
	votes, _ := store.Votes(pollID)
	if len(votes) != 2 {
		t.Fatalf("%d votes, want 2", len(votes))
	}
	last, ok := votes[1].Content.Parsed.(*event.PollResponseEventContent)
	if !ok || len(last.Response.Answers) != 1 || last.Response.Answers[0] != "b" {
		t.Fatalf("the newest vote is not last: %+v", votes[1].Content.Parsed)
	}
}

func TestMediaExtensionKeepsOnlyPlainExtensions(t *testing.T) {
	cases := map[string]string{
		"photo.JPG":        ".jpg",
		"voice.m4a":        ".m4a",
		"x./../../evil":    ".png", // falls back to the mime type
		"name.a b":         ".png",
		"archive.toolongx": ".png",
		"noext":            ".png",
	}
	for name, want := range cases {
		if got := mediaExtension("image/png", name); got != want {
			t.Errorf("mediaExtension(%q) = %q, want %q", name, got, want)
		}
	}
}

// When someone reads your message, Nook hears that the chat changed and reads it at once: who read it (and when) must
// be kept by then, or their ticks wait for the chat's next change.
func TestReadIsKeptBeforeNookHearsOfIt(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	room := id.RoomID("!r:" + serverName)
	friend := id.UserID("@signal_friend:" + serverName)
	start := time.UnixMilli(1_000_000)
	if err = store.CreateRoom(room, "local-signal", "Friend", "", true, start); err != nil {
		t.Fatal(err)
	}
	mine, _ := store.Add("", room, me, event.EventMessage,
		&event.Content{Parsed: &event.MessageEventContent{MsgType: event.MsgText, Body: "hi"}}, start.Add(time.Second), "")
	var readsWhenTold []Read
	told := false
	store.changed = func(kind string, changed id.RoomID) {
		if changed == room && !told {
			told = true
			readsWhenTold = store.Reads(room)
		}
	}
	in := &intent{m: &LocalMatrix{store: store}, user: friend}
	if err = in.MarkRead(context.Background(), room, mine, start.Add(2*time.Second)); err != nil {
		t.Fatal(err)
	}
	if !told || len(readsWhenTold) != 1 || readsWhenTold[0].User != friend {
		t.Fatalf("told %v, reads then %+v", told, readsWhenTold)
	}
}

// An edit, an emoji and taking an emoji back each name the message they changed on the live line, and that message can
// be read by its id however far back it is.
func TestAChangeNamesItsMessage(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	room := id.RoomID("!r:" + serverName)
	friend := id.UserID("@signal_friend:" + serverName)
	start := time.UnixMilli(1_000_000)
	if err = store.CreateRoom(room, "local-signal", "Friend", "", true, start); err != nil {
		t.Fatal(err)
	}
	text := func(body string) *event.Content {
		return &event.Content{Parsed: &event.MessageEventContent{MsgType: event.MsgText, Body: body}}
	}
	old, _ := store.Add("", room, friend, event.EventMessage, text("old"), start.Add(time.Second), "")
	for i := 0; i < 40; i++ {
		_, _ = store.Add("", room, friend, event.EventMessage, text("later"), start.Add(time.Duration(2+i)*time.Second), "")
	}
	var named []id.EventID
	store.changedMessage = func(kind string, changed id.RoomID, message id.EventID) { named = append(named, message) }

	edit := &event.MessageEventContent{MsgType: event.MsgText, Body: "* old!", NewContent: &event.MessageEventContent{MsgType: event.MsgText, Body: "old!"}}
	edit.RelatesTo = (&event.RelatesTo{}).SetReplace(old)
	_, _ = store.Add("", room, friend, event.EventMessage, &event.Content{Parsed: edit}, start.Add(time.Minute), "")
	reaction := &event.ReactionEventContent{RelatesTo: event.RelatesTo{Type: event.RelAnnotation, EventID: old, Key: "👍"}}
	emoji, _ := store.Add("", room, friend, event.EventReaction, &event.Content{Parsed: reaction}, start.Add(2*time.Minute), "")
	_, _ = store.Add("", room, friend, event.EventRedaction, &event.Content{Parsed: &event.RedactionEventContent{Redacts: emoji}}, start.Add(3*time.Minute), "")
	if len(named) != 3 || named[0] != old || named[1] != old || named[2] != old {
		t.Fatalf("named %v, want the old message three times", named)
	}
	list, err := store.MessagesByID(room, []id.EventID{old, "$unknown"})
	if err != nil || len(list) != 1 || list[0].ID != old || list[0].Edited == nil || list[0].Edited.Body != "old!" {
		t.Fatalf("by id: %v %+v", err, list)
	}
}

// A quiet app's chats stay in the list per app however many newer chats a busy app has.
func TestStoreRoomsPerBridge(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	start := time.UnixMilli(1_000_000)
	friend := id.UserID("@whatsapp_friend:" + serverName)
	text := &event.Content{Parsed: &event.MessageEventContent{MsgType: event.MsgText, Body: "hi"}}
	for i := 0; i < 5; i++ {
		room := id.RoomID("!busy" + string(rune('a'+i)) + ":" + serverName)
		if err = store.CreateRoom(room, "local-whatsapp", "Busy", "", true, start); err != nil {
			t.Fatal(err)
		}
		_, _ = store.Add("", room, friend, event.EventMessage, text, start.Add(time.Duration(10+i)*time.Second), "")
	}
	quiet := id.RoomID("!quiet:" + serverName)
	if err = store.CreateRoom(quiet, "local-linkedin", "Quiet", "", true, start); err != nil {
		t.Fatal(err)
	}
	_, _ = store.Add("", quiet, friend, event.EventMessage, text, start.Add(time.Second), "")

	all, _ := store.Rooms(me, 3, false)
	if len(all) != 3 || all[0].Bridge != "local-whatsapp" || all[2].Bridge != "local-whatsapp" {
		t.Fatalf("newest of all: %+v", all)
	}
	per, _ := store.Rooms(me, 3, true)
	bridges := map[string]int{}
	for _, room := range per {
		bridges[room.Bridge]++
	}
	if len(per) != 4 || bridges["local-whatsapp"] != 3 || bridges["local-linkedin"] != 1 || per[3].ID != quiet {
		t.Fatalf("newest per app: %+v", bridges)
	}
}
