import httpx

from apps.extraction import service as extraction_service
from apps.extraction import transcripts as extraction_transcripts


def test_extraction_http_providers_close_owned_httpx_clients(monkeypatch):
    created_clients: list[httpx.Client] = []
    real_client_cls = httpx.Client

    def tracking_client(*args, **kwargs):
        kwargs["transport"] = httpx.MockTransport(
            lambda req: httpx.Response(200, text="<html><body><p>Hello</p></body></html>")
        )
        instance = real_client_cls(*args, **kwargs)
        created_clients.append(instance)
        return instance

    monkeypatch.setattr(extraction_service.httpx, "Client", tracking_client)

    doc1 = extraction_service.DirectHTTPFetcher().fetch("https://example.org/article")
    assert doc1.status_code == 200
    assert created_clients[-1].is_closed

    doc2 = extraction_service.FxTwitterProvider().fetch("https://x.com/alice/status/1234567890")
    assert doc2.provider_used == "fxtwitter"
    assert created_clients[-1].is_closed

    doc3 = extraction_service.FirecrawlLocalProvider(
        base_url="http://127.0.0.1:3002"
    ).fetch("https://example.org/local")
    assert doc3.provider_used == "firecrawl_local"
    assert created_clients[-1].is_closed

    doc4 = extraction_service.CloudflareBrowserRunProvider(
        endpoint_url="https://browser.example.org/render"
    ).fetch("https://example.org/dynamic")
    assert doc4.provider_used == "cf_browser_run"
    assert created_clients[-1].is_closed

    assert len(created_clients) == 4
    assert all(c.is_closed for c in created_clients)


def test_publisher_podcast_transcript_provider_reuses_and_closes_owned_httpx_client(monkeypatch):
    rss_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
      <channel>
        <item>
          <title>Episode 1</title>
          <enclosure url="https://cdn.example.org/ep1.mp3" type="audio/mpeg"/>
          <podcast:transcript url="https://cdn.example.org/ep1.vtt" type="text/vtt" language="en"/>
        </item>
      </channel>
    </rss>"""
    vtt_body = "WEBVTT\n\n00:00:00.000 --> 00:00:03.000\nHost: Welcome to episode one.\n"

    created_clients: list[httpx.Client] = []
    real_client_cls = httpx.Client

    def handler(req: httpx.Request) -> httpx.Response:
        if str(req.url).endswith("feed.xml"):
            return httpx.Response(200, text=rss_xml, headers={"content-type": "application/xml"})
        return httpx.Response(200, text=vtt_body, headers={"content-type": "text/vtt"})

    def tracking_client(*args, **kwargs):
        kwargs["transport"] = httpx.MockTransport(handler)
        instance = real_client_cls(*args, **kwargs)
        created_clients.append(instance)
        return instance

    monkeypatch.setattr(extraction_transcripts.httpx, "Client", tracking_client)

    provider = extraction_transcripts.PublisherPodcastTranscriptProvider(
        rss_feed_url="https://cdn.example.org/feed.xml",
        episode_audio_url="https://cdn.example.org/ep1.mp3",
    )
    tracks = provider.fetch_tracks("https://cdn.example.org/ep1.mp3")
    assert len(tracks) == 1
    assert tracks[0].segments[0]["text"] == "Welcome to episode one."
    # One shared client for both RSS + VTT fetches, and deterministically closed on exit!
    assert len(created_clients) == 1
    assert created_clients[0].is_closed
