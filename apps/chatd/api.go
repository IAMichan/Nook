package main

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

// API is the local HTTP and WebSocket API Nook reads, on 127.0.0.1 only and behind a token. Its routes and JSON are
// the ones Nook's client reads (ChatServiceData, ChatLinkData).
type API struct {
	token   string
	store   *Store
	nets    []*Network
	byID    map[string]*Network
	logins  *Logins
	live    *Hub
	log     zerolog.Logger
	version string
}

func NewAPI(token string, store *Store, nets []*Network, live *Hub, log zerolog.Logger, version string) *API {
	byID := make(map[string]*Network, len(nets))
	for _, net := range nets {
		byID[net.ID] = net
	}
	return &API{token: token, store: store, nets: nets, byID: byID, logins: NewLogins(), live: live, log: log, version: version}
}

func (a *API) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/info", a.info)
	mux.HandleFunc("GET /v1/bridges", a.authed(a.bridges))
	mux.HandleFunc("POST /v1/bridges/{bridge}/login-sessions", a.authed(a.startLogin))
	mux.HandleFunc("GET /v1/bridges/{bridge}/login-sessions/{session}", a.authed(a.getLogin))
	mux.HandleFunc("DELETE /v1/bridges/{bridge}/login-sessions/{session}", a.authed(a.cancelLogin))
	mux.HandleFunc("POST /v1/bridges/{bridge}/login-sessions/{session}/steps/{step}", a.authed(a.submitStep))
	mux.HandleFunc("POST /v1/bridges/{bridge}/logins/{login}/remove", a.authed(a.removeLogin))
	mux.HandleFunc("GET /v1/chats", a.authed(a.chats))
	mux.HandleFunc("PATCH /v1/chats/{chat}", a.authed(a.patchChat))
	mux.HandleFunc("POST /v1/chats/{chat}/read", a.authed(a.markRead))
	mux.HandleFunc("POST /v1/chats/{chat}/unread", a.authed(a.markUnread))
	mux.HandleFunc("POST /v1/chats/{chat}/archive", a.authed(a.archive))
	mux.HandleFunc("GET /v1/chats/{chat}/messages", a.authed(a.messages))
	mux.HandleFunc("POST /v1/chats/{chat}/paginate", a.authed(a.paginate))
	mux.HandleFunc("POST /v1/chats/{chat}/messages", a.authed(a.send))
	mux.HandleFunc("PUT /v1/chats/{chat}/messages/{message}", a.authed(a.edit))
	mux.HandleFunc("DELETE /v1/chats/{chat}/messages/{message}", a.authed(a.redact))
	mux.HandleFunc("POST /v1/chats/{chat}/messages/{message}/reactions", a.authed(a.react))
	mux.HandleFunc("DELETE /v1/chats/{chat}/messages/{message}/reactions/{key}", a.authed(a.unreact))
	mux.HandleFunc("POST /v1/chats/{chat}/messages/{message}/vote", a.authed(a.vote))
	mux.HandleFunc("POST /v1/assets/upload/base64", a.authed(a.upload))
	mux.HandleFunc("POST /v1/assets/download", a.authed(a.download))
	mux.HandleFunc("GET /v1/ws", a.authed(a.live.Serve))
	return mux
}

func (a *API) authed(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		given := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(given), []byte(a.token)) != 1 {
			writeError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		next(w, r)
	}
}

func writeJSON(w http.ResponseWriter, code int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(body)
}

func writeError(w http.ResponseWriter, code int, message string) {
	writeJSON(w, code, map[string]any{"error": message, "message": message})
}

func readJSON(r *http.Request, into any) error {
	if r.Body == nil {
		return nil
	}
	err := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 200<<20)).Decode(into)
	if err != nil && !errors.Is(err, http.ErrBodyReadAfterClose) && err.Error() != "EOF" {
		return err
	}
	return nil
}

func (a *API) info(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"app": "nook-chatd", "version": a.version})
}

// MARK: Linking

func (a *API) bridges(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, bridgesJSON(r.Context(), a.nets))
}

func (a *API) network(w http.ResponseWriter, r *http.Request) *Network {
	net := a.byID[r.PathValue("bridge")]
	if net == nil || net.Bridge == nil {
		writeError(w, http.StatusNotFound, "no such chat app")
		return nil
	}
	return net
}

func (a *API) session(w http.ResponseWriter, r *http.Request) *LoginSession {
	session := a.logins.Get(r.PathValue("session"))
	if session == nil || session.Network.ID != r.PathValue("bridge") {
		writeError(w, http.StatusNotFound, "no such login")
		return nil
	}
	return session
}

func (a *API) startLogin(w http.ResponseWriter, r *http.Request) {
	net := a.network(w, r)
	if net == nil {
		return
	}
	session, err := a.logins.Start(r.Context(), net)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, session.JSON())
}

func (a *API) getLogin(w http.ResponseWriter, r *http.Request) {
	if session := a.session(w, r); session != nil {
		writeJSON(w, http.StatusOK, session.JSON())
	}
}

func (a *API) cancelLogin(w http.ResponseWriter, r *http.Request) {
	if session := a.session(w, r); session != nil {
		session.Cancel()
		writeJSON(w, http.StatusOK, session.JSON())
	}
}

func (a *API) submitStep(w http.ResponseWriter, r *http.Request) {
	session := a.session(w, r)
	if session == nil {
		return
	}
	var body struct {
		Type   string            `json:"type"`
		Fields map[string]string `json:"fields"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	// Waiting for a scan answers a little before Nook's own 120 s timeout; Nook then asks again.
	if err := session.Submit(r.PathValue("step"), body.Type, body.Fields, 100*time.Second); err != nil {
		writeError(w, http.StatusConflict, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, session.JSON())
}

func (a *API) removeLogin(w http.ResponseWriter, r *http.Request) {
	net := a.network(w, r)
	if net == nil {
		return
	}
	user, err := net.User(r.Context())
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	for _, login := range user.GetUserLogins() {
		if string(login.ID) == r.PathValue("login") {
			login.Logout(r.Context())
			writeJSON(w, http.StatusOK, map[string]any{"success": true})
			return
		}
	}
	writeError(w, http.StatusNotFound, "no such account")
}

// MARK: Chats

func fileURL(path string) string {
	if path == "" {
		return ""
	}
	return (&url.URL{Scheme: "file", Path: path}).String()
}

func (a *API) mediaURL(uri string) string {
	if uri == "" {
		return ""
	}
	path, _, _ := a.store.MediaPath(id.ContentURIString(uri))
	return fileURL(path)
}

// selfIDs are you in a network: the local user, and your own account there as the network shows it.
func (a *API) isSelf(ctx context.Context, net *Network, user id.UserID) bool {
	if user == me {
		return true
	}
	ghost, ok := net.Matrix.ParseGhostMXID(user)
	if !ok {
		return false
	}
	bridgeUser, err := net.User(ctx)
	if err != nil {
		return false
	}
	for _, login := range bridgeUser.GetUserLoginIDs() {
		if string(login) == string(ghost) {
			return true
		}
	}
	return false
}

func (a *API) chatJSON(ctx context.Context, room *Room) map[string]any {
	net := a.byID[room.Bridge]
	members, _ := a.store.Members(room.ID)
	users := make([]id.UserID, 0, len(members))
	for _, member := range members {
		users = append(users, member.User)
	}
	extras := a.store.ProfileExtras(users)
	levels := &event.PowerLevelsEventContent{}
	if raw := a.store.RoomColumn(room.ID, "power_levels"); raw != "" {
		_ = json.Unmarshal([]byte(raw), levels)
	}
	var people []map[string]any
	var others []string
	for _, member := range members {
		if member.Membership != event.MembershipJoin || (net != nil && member.User == net.Matrix.botMXID()) {
			continue
		}
		self := net != nil && a.isSelf(ctx, net, member.User)
		person := map[string]any{"id": string(member.User), "fullName": member.Name, "imgURL": a.mediaURL(member.Avatar),
			"isSelf": self}
		// What the network says of them besides their name: identifiers (a number, a username) and whether they are a bot.
		if extra := extras[member.User]; extra != nil {
			if ids, ok := extra["com.beeper.bridge.identifiers"].([]any); ok && len(ids) > 0 {
				person["identifiers"] = ids
			}
			if bot, _ := extra["com.beeper.bridge.is_network_bot"].(bool); bot {
				person["isBot"] = true
			}
		}
		if level, ok := levels.Users[member.User]; ok && level >= 50 {
			person["isAdmin"] = true
		}
		people = append(people, person)
		if !self && member.Name != "" {
			others = append(others, member.Name)
		}
	}
	title := room.Name
	if title == "" {
		title = strings.Join(others, ", ")
	}
	kind := "group"
	if room.IsDirect {
		kind = "single"
	}
	network := room.Bridge
	if net != nil {
		network = net.App
	}
	res := map[string]any{
		"id": string(room.ID), "accountID": room.Bridge, "network": network, "title": title, "type": kind,
		"unreadCount": room.Unread, "lastActivity": time.UnixMilli(room.LastTS).UTC().Format(time.RFC3339Nano),
		"imgURL": a.mediaURL(room.Avatar), "participants": map[string]any{"items": people},
		"isPinned": room.Pinned, "isMuted": room.Muted, "isArchived": room.Archived, "canVote": a.votes(ctx, net),
	}
	if account := a.accountName(ctx, net, room); account != "" {
		res["account"] = account
	}
	// A group's topic (its description), and how long messages last when the chat makes them disappear.
	if room.Topic != "" {
		res["description"] = room.Topic
	}
	if net != nil && net.Bridge != nil {
		if portal, err := net.Bridge.GetPortalByMXID(ctx, room.ID); err == nil && portal != nil {
			if portal.Disappear.Type != "" && portal.Disappear.Timer > 0 {
				res["disappearAfter"] = portal.Disappear.Timer.Seconds()
			}
			if features := chatFeatures(ctx, net, portal); features != nil {
				res["capabilities"] = features
			}
		}
	}
	return res
}

func loginAccountName(login *bridgev2.UserLogin) string {
	if login == nil {
		return ""
	}
	name := login.RemoteProfile.Username
	if name == "" {
		name = login.RemoteProfile.Name
	}
	if name == "" {
		name = login.RemoteName
	}
	return name
}

// accountName is the linked account a chat belongs to: the login it was bridged for (a private chat), else the logins
// that are in it (a group). With several logins of the network and none known for the chat it says nothing, so Nook
// does not name the wrong account.
func (a *API) accountName(ctx context.Context, net *Network, room *Room) string {
	if net == nil {
		return ""
	}
	if net.Bridge != nil {
		if portal, err := net.Bridge.GetPortalByMXID(ctx, room.ID); err == nil && portal != nil {
			if logins, err := net.Bridge.GetUserLoginsInPortal(ctx, portal.PortalKey); err == nil {
				var names []string
				for _, login := range logins {
					if name := loginAccountName(login); name != "" && !slices.Contains(names, name) {
						names = append(names, name)
					}
				}
				if len(names) > 0 {
					return strings.Join(names, ", ")
				}
			}
		}
	}
	if user, err := net.User(ctx); err == nil {
		if logins := user.GetUserLogins(); len(logins) == 1 {
			return loginAccountName(logins[0])
		}
	}
	return ""
}

func limitParam(r *http.Request, fallback, most int) int {
	if n, err := strconv.Atoi(r.URL.Query().Get("limit")); err == nil && n > 0 {
		return min(n, most)
	}
	return fallback
}

func (a *API) chats(w http.ResponseWriter, r *http.Request) {
	// `perApp=1`: `limit` counts per linked app, so every app brings its newest chats however busy the others are.
	perApp := r.URL.Query().Get("perApp") == "1"
	rooms, err := a.store.Rooms(me, limitParam(r, 50, 500), perApp)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	items := make([]map[string]any, 0, len(rooms))
	for _, room := range rooms {
		if a.byID[room.Bridge] == nil {
			continue
		}
		items = append(items, a.chatJSON(r.Context(), room))
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items})
}

// chat is the room of the request, with its network.
func (a *API) chat(w http.ResponseWriter, r *http.Request) (*Room, *Network) {
	room, err := a.store.Room(me, id.RoomID(r.PathValue("chat")))
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return nil, nil
	}
	if room == nil || a.byID[room.Bridge] == nil || a.byID[room.Bridge].Bridge == nil {
		writeError(w, http.StatusNotFound, "no such chat")
		return nil, nil
	}
	return room, a.byID[room.Bridge]
}

func (a *API) messages(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	// `before` (Unix milliseconds) reads further back, from the oldest message the app shows: no end to the history.
	var list []*Stored
	var err error
	// `ids` (comma separated) reads those messages, wherever they are in the chat: one the live line said changed.
	if raw := r.URL.Query().Get("ids"); raw != "" {
		var wanted []id.EventID
		for _, part := range strings.Split(raw, ",") {
			if part = strings.TrimSpace(part); part != "" {
				wanted = append(wanted, id.EventID(part))
			}
		}
		list, err = a.store.MessagesByID(room.ID, wanted)
	} else if before, perr := strconv.ParseInt(r.URL.Query().Get("before"), 10, 64); perr == nil && before > 0 {
		list, err = a.store.MessagesBefore(room.ID, before, limitParam(r, 30, 500))
	} else {
		list, err = a.store.Messages(room.ID, limitParam(r, 30, 500))
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	ids := make([]id.EventID, len(list))
	for i, e := range list {
		ids[i] = e.ID
	}
	reactions, _ := a.store.Reactions(ids)
	names := map[id.UserID]string{}
	if members, err := a.store.Members(room.ID); err == nil {
		for _, member := range members {
			names[member.User] = member.Name
		}
	}
	reads := a.store.Reads(room.ID)
	items := make([]map[string]any, 0, len(list))
	for _, e := range list {
		if e.Sender == net.Matrix.botMXID() && !strings.HasPrefix(e.Type, "m.room.") {
			continue
		}
		items = append(items, a.messageJSON(r.Context(), net, room, e, reactions[e.ID], names, reads))
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items})
}

// paginate brings in the chat's next batch of older messages from its network when you scroll back:
// `{"hasMore": bool}` once they are in the chat's messages. A network that has to ask the phone first (WhatsApp, for
// what is older than its first sync) answers `hasMore` while the phone sends them; they come in shortly after.
func (a *API) paginate(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	ctx := r.Context()
	portal, err := net.Bridge.GetPortalByMXID(ctx, room.ID)
	if err != nil || portal == nil {
		writeError(w, http.StatusNotFound, "no such chat")
		return
	}
	var source *bridgev2.UserLogin
	if logins, err := net.Bridge.GetUserLoginsInPortal(ctx, portal.PortalKey); err == nil {
		for _, login := range logins {
			if login.Client != nil && login.Client.IsLoggedIn() {
				source = login
				break
			}
		}
	}
	if source == nil {
		writeError(w, http.StatusConflict, "the account of this chat is not linked")
		return
	}
	task, err := net.Bridge.DB.BackfillTask.GetNextForPortal(ctx, portal.PortalKey, false)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if task == nil || task.IsDone {
		writeJSON(w, http.StatusOK, map[string]any{"hasMore": false})
		return
	}
	done := make(chan error, 1)
	net.Bridge.WakeupBackfillQueue(&bridgev2.ManualBackfill{Source: source, Portal: portal, DoneCallback: func(err error) {
		select {
		case done <- err:
		default:
		}
	}})
	select {
	case err = <-done:
	case <-time.After(60 * time.Second):
		err = errors.New("the network did not answer in time")
	case <-ctx.Done():
		return
	}
	if err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	next, err := net.Bridge.DB.BackfillTask.GetNextForPortal(ctx, portal.PortalKey, false)
	writeJSON(w, http.StatusOK, map[string]any{"hasMore": err == nil && next != nil && !next.IsDone})
}

func (a *API) messageJSON(ctx context.Context, net *Network, room *Room, e *Stored, reactions []*Stored, names map[id.UserID]string,
	reads []Read) map[string]any {
	mine := a.isSelf(ctx, net, e.Sender)
	out := map[string]any{
		"id": string(e.ID), "chatID": string(room.ID), "timestamp": time.UnixMilli(e.TS).UTC().Format(time.RFC3339Nano),
		"senderID": string(e.Sender), "senderName": names[e.Sender], "isSender": mine, "isDeleted": e.Deleted, "isEdited": e.Edited != nil, "type": "TEXT",
	}
	if e.Type == event.StateMember.Type {
		// Someone came in or went: who (`userID`, by name), and who did it (the sender, when the network says).
		var change struct {
			Membership event.Membership `json:"membership"`
		}
		_ = json.Unmarshal(e.Content.VeryRaw, &change)
		if change.Membership == "" {
			if member, ok := e.Content.Parsed.(*event.MemberEventContent); ok {
				change.Membership = member.Membership
			}
		}
		user := id.UserID(e.Target)
		out["type"] = "MEMBERSHIP"
		out["text"] = ""
		out["membership"] = map[string]any{"membership": string(change.Membership), "userID": string(user),
			"userName": names[user], "isSelf": a.isSelf(ctx, net, user)}
		return out
	}
	if e.Type == event.StateRoomName.Type || e.Type == event.StateTopic.Type || e.Type == event.StateRoomAvatar.Type {
		// The room itself changed: its new name, topic or picture (empty: taken away), by the sender when known.
		var change struct {
			Value string `json:"value"`
		}
		_ = json.Unmarshal(e.Content.VeryRaw, &change)
		kind := map[string]string{event.StateRoomName.Type: "renamed", event.StateTopic.Type: "described"}[e.Type]
		if e.Type == event.StateRoomAvatar.Type {
			kind = "photo"
			if change.Value == "" {
				kind = "photoRemoved"
			}
			change.Value = ""
		}
		out["type"] = "GROUP_CHANGE"
		out["text"] = ""
		out["groupChange"] = map[string]any{"kind": kind, "text": change.Value}
		return out
	}
	if poll, ok := e.Content.Parsed.(*event.PollStartEventContent); ok {
		out["type"] = "POLL"
		out["text"] = poll.PollStart.Question.GetText()
		out["poll"] = a.pollJSON(ctx, net, e.ID, &poll.PollStart)
		return out
	}
	content, _ := e.Content.Parsed.(*event.MessageEventContent)
	if content == nil {
		content = &event.MessageEventContent{}
	}
	shown := content
	if e.Edited != nil {
		shown = e.Edited
		if shown.URL == "" && content.URL != "" {
			edited := *content
			edited.Body = shown.Body
			shown = &edited
		}
	}
	text := shown.Body
	switch {
	case e.Type == event.EventSticker.Type || shown.MsgType == event.MsgImage || shown.MsgType == event.MsgVideo ||
		shown.MsgType == event.MsgAudio || shown.MsgType == event.MsgFile:
		name := shown.FileName
		if name == "" {
			name = shown.Body
			text = ""
		} else if shown.Body == name {
			text = ""
		}
		attachment := map[string]any{"fileName": name, "srcURL": a.mediaURL(string(shown.URL)), "isSticker": e.Type == event.EventSticker.Type,
			"isVoiceNote": shown.MSC3245Voice != nil}
		kind := "FILE"
		switch {
		case e.Type == event.EventSticker.Type:
			attachment["type"], kind = "img", "STICKER"
		case shown.MsgType == event.MsgImage:
			attachment["type"], kind = "img", "IMAGE"
		case shown.MsgType == event.MsgVideo:
			attachment["type"], kind = "video", "VIDEO"
		case shown.MsgType == event.MsgAudio:
			attachment["type"], kind = "audio", "AUDIO"
			if shown.MSC3245Voice != nil {
				kind = "VOICE"
			}
		default:
			attachment["type"] = "unknown"
		}
		if info := shown.Info; info != nil {
			attachment["mimeType"] = info.MimeType
			attachment["isGif"] = info.MauGIF
			if info.Duration > 0 {
				attachment["duration"] = float64(info.Duration) / 1000
			}
		}
		out["attachments"] = []map[string]any{attachment}
		out["type"] = kind
	case shown.MsgType == event.MsgLocation:
		out["type"] = "LOCATION"
		if text == "" {
			text = shown.GeoURI
		}
	case shown.MsgType == event.MsgEmote:
		text = "* " + text
	}
	out["text"] = text
	if replyTo := content.RelatesTo.GetReplyTo(); replyTo != "" {
		out["linkedMessageID"] = string(replyTo)
	}
	// Who the message tags (Matrix's m.mentions, which each bridge fills from its app's own tags), you as `me`, the id
	// your reactions and the participants' isSelf use: Nook tells a quiet group's message that names you.
	mentions := shown.Mentions
	if mentions == nil {
		mentions = content.Mentions
	}
	if mentions != nil && len(mentions.UserIDs) > 0 {
		ids := make([]string, 0, len(mentions.UserIDs))
		for _, user := range mentions.UserIDs {
			if a.isSelf(ctx, net, user) {
				user = me
			}
			ids = append(ids, string(user))
		}
		out["mentions"] = ids
	}
	list := make([]map[string]any, 0, len(reactions))
	for _, reaction := range reactions {
		if r, ok := reaction.Content.Parsed.(*event.ReactionEventContent); ok {
			participant := string(reaction.Sender)
			if a.isSelf(ctx, net, reaction.Sender) {
				participant = string(me)
			}
			list = append(list, map[string]any{"reactionKey": r.RelatesTo.Key, "participantID": participant})
		}
	}
	out["reactions"] = list
	if mine {
		if e.Status != "" && e.Status != string(event.MessageStatusSuccess) {
			out["sendStatus"] = map[string]any{"status": e.Status, "message": e.StatusText}
		}
		// Who read it and when: a time in a private chat, a time per person in a group. A read
		// from before the chat helper kept them per person only says that it was read.
		readBy := ReadBy(reads, e.TS)
		for user := range readBy {
			if a.isSelf(ctx, net, user) {
				delete(readBy, user)
			}
		}
		switch {
		case len(readBy) > 0 && room.IsDirect:
			first := int64(0)
			for _, at := range readBy {
				if first == 0 || at < first {
					first = at
				}
			}
			out["seen"] = time.UnixMilli(first).UTC().Format(time.RFC3339Nano)
		case len(readBy) > 0:
			seen := map[string]any{}
			for user, at := range readBy {
				seen[string(user)] = time.UnixMilli(at).UTC().Format(time.RFC3339Nano)
			}
			out["seen"] = seen
		case room.OthersReadTS >= e.TS:
			out["seen"] = true
		}
	}
	return out
}

// pollJSON is a poll with each option's voters (by their id; you as "me"), from each person's newest vote.
func (a *API) pollJSON(ctx context.Context, net *Network, poll id.EventID, start *event.PollStart) map[string]any {
	choices := map[id.UserID][]string{}
	if votes, err := a.store.Votes(poll); err == nil {
		for _, vote := range votes {
			if response, ok := vote.Content.Parsed.(*event.PollResponseEventContent); ok {
				voter := vote.Sender
				if a.isSelf(ctx, net, voter) {
					voter = me
				}
				choices[voter] = response.Response.Answers
			}
		}
	}
	options := make([]map[string]any, 0, len(start.Answers))
	for _, answer := range start.Answers {
		voters := []string{}
		for voter, chosen := range choices {
			if slices.Contains(chosen, answer.ID) {
				voters = append(voters, string(voter))
			}
		}
		slices.Sort(voters)
		options = append(options, map[string]any{"id": answer.ID, "text": answer.GetText(), "voters": voters})
	}
	return map[string]any{"question": start.Question.GetText(), "multiple": start.MaxSelections > 1, "options": options}
}

// MARK: Sending and acting

// queue hands an event from you to the network's bridge, as Matrix would.
func (a *API) queue(ctx context.Context, net *Network, room id.RoomID, evtType event.Type, content any) *event.Event {
	evt := &event.Event{ID: newEventID(), RoomID: room, Sender: me, Type: evtType, Timestamp: time.Now().UnixMilli(),
		Content: event.Content{Parsed: content}}
	evt.Content.VeryRaw, _ = json.Marshal(content)
	if redaction, ok := content.(*event.RedactionEventContent); ok {
		evt.Redacts = redaction.Redacts
	}
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return evt
}

func (a *API) send(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	var body struct {
		Text       string `json:"text"`
		ReplyTo    string `json:"replyToMessageID"`
		Attachment *struct {
			UploadID string  `json:"uploadID"`
			Type     string  `json:"type"`
			FileName string  `json:"fileName"`
			MimeType string  `json:"mimeType"`
			Duration float64 `json:"duration"`
		} `json:"attachment"`
		// People the text tags as "@Name": each becomes a Matrix pill, which the bridge sends as its app's own tag.
		Mentions []mention `json:"mentions"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	evtType := event.EventMessage
	content := &event.MessageEventContent{MsgType: event.MsgText, Body: strings.TrimSpace(body.Text)}
	if att := body.Attachment; att != nil {
		path, _, _ := a.store.MediaPath(id.ContentURIString(att.UploadID))
		if path == "" {
			writeError(w, http.StatusBadRequest, "unknown upload")
			return
		}
		content.URL = id.ContentURIString(att.UploadID)
		content.Info = &event.FileInfo{MimeType: att.MimeType, Duration: int(att.Duration * 1000)}
		if content.Body == "" {
			content.Body = att.FileName
		} else {
			content.FileName = att.FileName
		}
		switch att.Type {
		case "image":
			content.MsgType = event.MsgImage
		case "gif":
			content.MsgType = event.MsgImage
			content.Info.MauGIF = true
		case "sticker":
			evtType = event.EventSticker
			content.MsgType = ""
		case "video":
			content.MsgType = event.MsgVideo
		case "audio":
			content.MsgType = event.MsgAudio
		case "voice-note":
			content.MsgType = event.MsgAudio
			content.MSC3245Voice = &event.MSC3245Voice{}
			content.MSC1767Audio = &event.MSC1767Audio{Duration: int(att.Duration * 1000)}
		default:
			content.MsgType = event.MsgFile
		}
	}
	if content.Body == "" && content.URL == "" {
		writeError(w, http.StatusBadRequest, "nothing to send")
		return
	}
	if content.URL == "" {
		tag(content, body.Mentions)
	}
	if body.ReplyTo != "" {
		content.RelatesTo = (&event.RelatesTo{}).SetReplyTo(id.EventID(body.ReplyTo))
	}
	evt := &event.Event{ID: newEventID(), RoomID: room.ID, Sender: me, Type: evtType, Timestamp: time.Now().UnixMilli(),
		Content: event.Content{Parsed: content}}
	evt.Content.VeryRaw, _ = json.Marshal(content)
	if _, err := a.store.Add(evt.ID, room.ID, me, evtType, &evt.Content, time.UnixMilli(evt.Timestamp), string(event.MessageStatusPending)); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	a.store.MarkRead(room.ID, evt.Timestamp)
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	writeJSON(w, http.StatusOK, map[string]any{"chatID": string(room.ID), "pendingMessageID": string(evt.ID)})
}

// mention is someone a message tags: their Matrix user id in the room and the name the text writes after "@".
type mention struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// tag gives a text message the HTML a Matrix client writes for a tag: every "@Name" of someone in mentions becomes a
// pill (a link to their user id), and m.mentions lists them, so each bridge sends its app's own tag. It walks the text
// once, so a pill is never matched again by a later name (or an id with a newline turned into <br> inside its link).
func tag(content *event.MessageEventContent, mentions []mention) {
	// The longest name first, so "@Anna Bakker" is not taken for "@Anna".
	mentions = slices.Clone(mentions)
	slices.SortStableFunc(mentions, func(a, b mention) int { return len(b.Name) - len(a.Name) })
	var formatted strings.Builder
	var ids []id.UserID
	for rest := content.Body; rest != ""; {
		if rest[0] == '@' {
			if i := slices.IndexFunc(mentions, func(m mention) bool {
				return m.ID != "" && m.Name != "" && strings.HasPrefix(rest[1:], m.Name)
			}); i >= 0 {
				m := mentions[i]
				formatted.WriteString(`<a href="https://matrix.to/#/` + html.EscapeString(m.ID) + `">` + html.EscapeString(m.Name) + `</a>`)
				if !slices.Contains(ids, id.UserID(m.ID)) {
					ids = append(ids, id.UserID(m.ID))
				}
				rest = rest[1+len(m.Name):]
				continue
			}
		}
		if rest[0] == '\n' {
			formatted.WriteString("<br>")
			rest = rest[1:]
			continue
		}
		// Plain text up to the next "@" or line break.
		next := strings.IndexAny(rest[1:], "@\n") + 1
		if next == 0 {
			next = len(rest)
		}
		formatted.WriteString(html.EscapeString(rest[:next]))
		rest = rest[next:]
	}
	if len(ids) == 0 {
		return
	}
	content.Format = event.FormatHTML
	content.FormattedBody = formatted.String()
	content.Mentions = &event.Mentions{UserIDs: ids}
}

func (a *API) edit(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	var body struct {
		Text string `json:"text"`
	}
	if err := readJSON(r, &body); err != nil || strings.TrimSpace(body.Text) == "" {
		writeError(w, http.StatusBadRequest, "nothing to change")
		return
	}
	target := id.EventID(r.PathValue("message"))
	text := strings.TrimSpace(body.Text)
	content := &event.MessageEventContent{MsgType: event.MsgText, Body: "* " + text,
		NewContent: &event.MessageEventContent{MsgType: event.MsgText, Body: text}}
	content.RelatesTo = (&event.RelatesTo{}).SetReplace(target)
	evt := a.queue(r.Context(), net, room.ID, event.EventMessage, content)
	_, _ = a.store.Add(evt.ID, room.ID, me, event.EventMessage, &evt.Content, time.Now(), "")
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

func (a *API) redact(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	content := &event.RedactionEventContent{Redacts: id.EventID(r.PathValue("message"))}
	evt := a.queue(r.Context(), net, room.ID, event.EventRedaction, content)
	_, _ = a.store.Add(evt.ID, room.ID, me, event.EventRedaction, &evt.Content, time.Now(), "")
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

func (a *API) react(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	var body struct {
		Key string `json:"reactionKey"`
	}
	if err := readJSON(r, &body); err != nil || body.Key == "" {
		writeError(w, http.StatusBadRequest, "no emoji")
		return
	}
	content := &event.ReactionEventContent{RelatesTo: event.RelatesTo{Type: event.RelAnnotation,
		EventID: id.EventID(r.PathValue("message")), Key: body.Key}}
	evt := a.queue(r.Context(), net, room.ID, event.EventReaction, content)
	_, _ = a.store.Add(evt.ID, room.ID, me, event.EventReaction, &evt.Content, time.Now(), "")
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

// vote is your vote on a poll, by its options' texts (an empty list takes it back), for a network that takes votes.
func (a *API) vote(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	var body struct {
		Answers []string `json:"answers"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, "no choice")
		return
	}
	target := id.EventID(r.PathValue("message"))
	var poll *event.PollStartEventContent
	if stored, err := a.store.Event(target); err == nil && stored != nil {
		poll, _ = stored.Content.Parsed.(*event.PollStartEventContent)
	}
	if poll == nil {
		writeError(w, http.StatusNotFound, "no such poll")
		return
	}
	if !a.votes(r.Context(), net) {
		writeError(w, http.StatusNotImplemented, "this network takes no votes")
		return
	}
	ids := []string{}
	for _, text := range body.Answers {
		for _, answer := range poll.PollStart.Answers {
			if answer.GetText() == text && !slices.Contains(ids, answer.ID) {
				ids = append(ids, answer.ID)
			}
		}
	}
	if len(ids) != len(body.Answers) {
		writeError(w, http.StatusBadRequest, "no such option")
		return
	}
	content := &event.PollResponseEventContent{RelatesTo: event.RelatesTo{Type: event.RelReference, EventID: target},
		Response: event.PollResponse{Answers: ids}}
	evt := a.queue(r.Context(), net, room.ID, event.EventUnstablePollResponse, content)
	_, _ = a.store.Add(evt.ID, room.ID, me, event.EventUnstablePollResponse, &evt.Content, time.Now(), "")
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

// votes says whether the chat's network takes votes on polls (its connector handles them: WhatsApp and Signal).
func (a *API) votes(ctx context.Context, net *Network) bool {
	if net == nil || net.Bridge == nil {
		return false
	}
	user, err := net.User(ctx)
	if err != nil {
		return false
	}
	for _, login := range user.GetUserLogins() {
		if _, ok := login.Client.(bridgev2.PollHandlingNetworkAPI); ok {
			return true
		}
	}
	return false
}

func (a *API) unreact(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	key, _ := url.PathUnescape(r.PathValue("key"))
	reaction, _ := a.store.Reaction(id.EventID(r.PathValue("message")), me, key)
	if reaction == nil {
		writeJSON(w, http.StatusOK, map[string]any{"success": true})
		return
	}
	content := &event.RedactionEventContent{Redacts: reaction.ID}
	evt := a.queue(r.Context(), net, room.ID, event.EventRedaction, content)
	_, _ = a.store.Add(evt.ID, room.ID, me, event.EventRedaction, &evt.Content, time.Now(), "")
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

func (a *API) markRead(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	a.store.MarkRead(room.ID, time.Now().UnixMilli())
	if newest := a.store.NewestMessage(room.ID); newest != nil {
		content := &event.ReceiptEventContent{newest.ID: {event.ReceiptTypeRead: {me: {Timestamp: time.Now()}}}}
		evt := &event.Event{RoomID: room.ID, Sender: me, Type: event.EphemeralEventReceipt, Content: event.Content{Parsed: content}}
		go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	}
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

func (a *API) accountData(net *Network, room id.RoomID, evtType event.Type, content any) {
	evt := &event.Event{RoomID: room, Sender: me, Type: evtType, Timestamp: time.Now().UnixMilli(), Content: event.Content{Parsed: content}}
	evt.Content.VeryRaw, _ = json.Marshal(content)
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
}

func (a *API) markUnread(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	a.store.SetRoom(room.ID, "marked_unread", 1)
	a.accountData(net, room.ID, event.AccountDataMarkedUnread, &event.MarkedUnreadEventContent{Unread: true})
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

// tags sends the room's tags as they now are: pinned is a favourite, archived is low priority.
func (a *API) tags(net *Network, room id.RoomID, pinned, archived bool) {
	tags := event.Tags{}
	if pinned {
		tags[event.RoomTagFavourite] = event.TagMetadata{}
	}
	if archived {
		tags[event.RoomTagLowPriority] = event.TagMetadata{}
	}
	a.accountData(net, room, event.AccountDataRoomTags, &event.TagEventContent{Tags: tags})
}

func (a *API) patchChat(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	var body struct {
		Pinned *bool `json:"isPinned"`
		Muted  *bool `json:"isMuted"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if body.Pinned != nil {
		a.store.SetRoom(room.ID, "pinned", boolInt(*body.Pinned))
		a.tags(net, room.ID, *body.Pinned, room.Archived)
	}
	if body.Muted != nil {
		a.store.SetRoom(room.ID, "muted", boolInt(*body.Muted))
		until := int64(0)
		if *body.Muted {
			until = -1
		}
		a.accountData(net, room.ID, event.AccountDataBeeperMute, &event.BeeperMuteEventContent{MutedUntil: until})
	}
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

func (a *API) archive(w http.ResponseWriter, r *http.Request) {
	room, net := a.chat(w, r)
	if room == nil {
		return
	}
	body := struct {
		Archived *bool `json:"archived"`
	}{}
	_ = readJSON(r, &body)
	archived := body.Archived == nil || *body.Archived
	a.store.SetRoom(room.ID, "archived", boolInt(archived))
	a.tags(net, room.ID, room.Pinned, archived)
	writeJSON(w, http.StatusOK, map[string]any{"success": true})
}

// MARK: Files

func (a *API) upload(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Content  string `json:"content"`
		FileName string `json:"fileName"`
		MimeType string `json:"mimeType"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	data, err := base64.StdEncoding.DecodeString(body.Content)
	if err != nil || len(data) == 0 {
		writeError(w, http.StatusBadRequest, "no file")
		return
	}
	uri, err := a.store.PutMediaBytes(data, body.MimeType, body.FileName)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"uploadID": string(uri), "srcURL": a.mediaURL(string(uri))})
}

func (a *API) download(w http.ResponseWriter, r *http.Request) {
	var body struct {
		URL string `json:"url"`
	}
	if err := readJSON(r, &body); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	local := a.mediaURL(body.URL)
	if local == "" {
		writeError(w, http.StatusNotFound, "unknown file")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"srcURL": local})
}
