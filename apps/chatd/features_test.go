package main

import (
	"testing"
	"time"

	"go.mau.fi/util/jsontime"
	"maunium.net/go/mautrix/event"
)

func TestFeaturesSayWhatAChatTakes(t *testing.T) {
	editFor := jsontime.S(15 * time.Minute)
	caps := &event.RoomFeatures{
		Edit: event.CapLevelFullySupported, EditMaxAge: &editFor, Delete: event.CapLevelFullySupported,
		Reaction: event.CapLevelFullySupported, AllowedReactions: []string{"👍", "❤️"}, MaxTextLength: 4096,
		File: event.FileFeatureMap{
			event.MsgImage: {MimeTypes: map[string]event.CapabilitySupportLevel{"image/jpeg": event.CapLevelFullySupported}},
			event.MsgFile:  {MimeTypes: map[string]event.CapabilitySupportLevel{"*/*": event.CapLevelRejected}},
		},
		Archive: true,
	}
	got := featuresJSON(caps)
	if got["edit"] != 2 || got["delete"] != 2 || got["reaction"] != 2 {
		t.Fatalf("levels: %v", got)
	}
	// Not offered in this network is a 0 that is there, not a key left out.
	if got["reply"] != 0 || got["poll"] != 0 || got["markAsUnread"] != false || got["deleteChat"] != false {
		t.Fatalf("absent features must be explicit: %v", got)
	}
	if got["editMaxAge"] != 900.0 || got["deleteMaxAge"] != nil || got["maxTextLength"] != 4096 || got["archive"] != true {
		t.Fatalf("limits: %v", got)
	}
	files := got["files"].(map[string]any)
	if files["image"] != 2 || files["file"] != 0 || files["video"] != 0 || files["voice"] != 0 {
		t.Fatalf("files: %v", files)
	}
}
