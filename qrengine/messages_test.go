//go:build ipod_link

package main

import "testing"

func TestRecipientUsesInternationalNumber(t *testing.T) {
	for _, tc := range []struct{ input, want string }{
		{"+55 (11) 99999-1234", "5511999991234"},
		{"5511999991234", "5511999991234"},
		{"011999991234", ""},
		{"55+11999991234", ""},
		{"grupo@example.com", ""},
		{"123", ""},
	} {
		t.Run(tc.input, func(t *testing.T) {
			if got := recipientNumber(tc.input); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}
