package main

import (
	"context"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/event"
)

// featureFiles are the kinds of file Nook sends, by the name it gives them, and the message type each network says it
// takes them as.
var featureFiles = map[string]event.CapabilityMsgType{
	"image": event.MsgImage, "video": event.MsgVideo, "audio": event.MsgAudio, "file": event.MsgFile,
	"voice": event.CapMsgVoice, "gif": event.CapMsgGIF, "sticker": event.CapMsgSticker,
}

// chatFeatures is what a chat takes from Nook, as its network says it (bridgev2's `GetCapabilities`, the
// `com.beeper.room_features` Beeper's own app reads to offer only what works): edits and deletions and for how long
// after sending, emoji (and which), answers, each kind of file, polls, places, the longest text, and archiving, marking
// unread and deleting the chat. Support levels are bridgev2's (-2 rejected … 2 fully supported); every key is always
// there, so a 0 means "not in this chat", never "not said". Nil when no linked account of its network is in the chat.
func chatFeatures(ctx context.Context, net *Network, portal *bridgev2.Portal) map[string]any {
	if net == nil || net.Bridge == nil || portal == nil {
		return nil
	}
	logins, err := net.Bridge.GetUserLoginsInPortal(ctx, portal.PortalKey)
	if err != nil {
		return nil
	}
	for _, login := range logins {
		if login == nil || login.Client == nil {
			continue
		}
		if caps := login.Client.GetCapabilities(ctx, portal); caps != nil {
			return featuresJSON(caps)
		}
	}
	return nil
}

func featuresJSON(caps *event.RoomFeatures) map[string]any {
	files := make(map[string]any, len(featureFiles))
	for name, kind := range featureFiles {
		files[name] = fileLevel(caps.File[kind])
	}
	res := map[string]any{
		"edit": int(caps.Edit), "delete": int(caps.Delete), "deleteForMe": caps.DeleteForMe,
		"reaction": int(caps.Reaction), "reply": int(caps.Reply), "poll": int(caps.Poll),
		"location": int(caps.LocationMessage), "archive": caps.Archive, "markAsUnread": caps.MarkAsUnread,
		"deleteChat": caps.DeleteChat, "files": files,
	}
	if caps.EditMaxAge != nil && caps.EditMaxAge.Duration > 0 {
		res["editMaxAge"] = caps.EditMaxAge.Seconds()
	}
	if caps.DeleteMaxAge != nil && caps.DeleteMaxAge.Duration > 0 {
		res["deleteMaxAge"] = caps.DeleteMaxAge.Seconds()
	}
	if caps.MaxTextLength > 0 {
		res["maxTextLength"] = caps.MaxTextLength
	}
	if len(caps.AllowedReactions) > 0 {
		res["allowedReactions"] = caps.AllowedReactions
	}
	return res
}

// fileLevel is the best support a network gives any type of this kind of file; 0 when it takes none.
func fileLevel(ff *event.FileFeatures) int {
	if ff == nil {
		return 0
	}
	best := event.CapLevelUnsupported
	for _, level := range ff.MimeTypes {
		best = max(best, level)
	}
	return int(best)
}
