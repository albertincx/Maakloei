package main

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
)

var (
	ddgResultLinkRe = regexp.MustCompile(`(?is)<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>`)
	ddgSnippetRe    = regexp.MustCompile(`(?is)<(?:a|div)[^>]*class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</(?:a|div)>`)
	htmlTagRe       = regexp.MustCompile(`(?s)<[^>]*>`)
	whitespaceRe    = regexp.MustCompile(`\s+`)
)

type webSearchArgs struct {
	Query      string `json:"query"`
	MaxResults int    `json:"max_results"`
}

type webSearchResult struct {
	Title   string
	URL     string
	Snippet string
}

func main() {
	var rawArgs string
	if len(os.Args) >= 2 {
		rawArgs = os.Args[1]
	} else {
		data, err := io.ReadAll(os.Stdin)
		if err == nil {
			rawArgs = string(data)
		}
	}

	out := execWebSearch(context.Background(), rawArgs)
	fmt.Print(out)
}

func execWebSearch(ctx context.Context, rawArgs string) string {
	var args webSearchArgs
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		// Fallback: treat rawArgs as plain query string
		args.Query = strings.TrimSpace(rawArgs)
	}
	query := strings.TrimSpace(args.Query)
	if query == "" {
		return "Error: query is required"
	}
	maxResults := args.MaxResults
	if maxResults <= 0 {
		maxResults = 5
	}
	if maxResults > 10 {
		maxResults = 10
	}

	results, err := searchDuckDuckGo(ctx, query, maxResults)
	if err != nil {
		return "Error: " + err.Error()
	}
	if len(results) == 0 {
		return "No results found for: " + query
	}

	var sb strings.Builder
	for i, r := range results {
		fmt.Fprintf(&sb, "%d. %s\n   %s\n", i+1, r.Title, r.URL)
		if r.Snippet != "" {
			fmt.Fprintf(&sb, "   %s\n", r.Snippet)
		}
		if i < len(results)-1 {
			sb.WriteString("\n")
		}
	}
	return sb.String()
}

var httpClient = &http.Client{
	Timeout: 15 * time.Second,
}

func searchDuckDuckGo(ctx context.Context, query string, maxResults int) ([]webSearchResult, error) {
	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	endpoint := "https://html.duckduckgo.com/html/?q=" + url.QueryEscape(query)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")
	req.Header.Set("Accept-Language", "en-US,en;q=0.9")

	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer func() {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		_ = resp.Body.Close()
	}()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("search request failed with status %d", resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	page := string(body)

	linkMatches := ddgResultLinkRe.FindAllStringSubmatch(page, maxResults)
	snippetMatches := ddgSnippetRe.FindAllStringSubmatch(page, maxResults)

	results := make([]webSearchResult, 0, len(linkMatches))
	for i, m := range linkMatches {
		rawHref := html.UnescapeString(m[1])
		cleanURL := unwrapDDGURL(rawHref)
		title := cleanHTMLText(m[2])
		snippet := ""
		if i < len(snippetMatches) {
			snippet = cleanHTMLText(snippetMatches[i][1])
		}
		if title == "" && cleanURL == "" {
			continue
		}
		results = append(results, webSearchResult{
			Title:   title,
			URL:     cleanURL,
			Snippet: snippet,
		})
	}
	return results, nil
}

func unwrapDDGURL(raw string) string {
	if strings.HasPrefix(raw, "//") {
		raw = "https:" + raw
	}
	u, err := url.Parse(raw)
	if err != nil {
		return raw
	}
	if uddg := u.Query().Get("uddg"); uddg != "" {
		return uddg
	}
	return raw
}

func cleanHTMLText(s string) string {
	s = htmlTagRe.ReplaceAllString(s, " ")
	s = html.UnescapeString(s)
	s = whitespaceRe.ReplaceAllString(strings.TrimSpace(s), " ")
	return s
}
