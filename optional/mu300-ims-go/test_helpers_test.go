package main

import (
	"bytes"
	"os"
)

func osReadFileCompat(path string) ([]byte, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return bytes.TrimSpace(b), nil
}
