#!/usr/bin/env python3
"""Watch Uniswap Governance #26297, Morpho Forum #2301, and Morpho PR #8
for new replies, moderation approvals, likes, or PR review/comment updates.

Stores persistent state in:
  /Users/wangtangjie/Projects/uniswap-session-pricing/.cache/forum_watch_state.json
Fires a macOS desktop notification via osascript only when real diffs occur
after the baseline has been initialized.
"""

from __future__ import annotations

import argparse
import html
import json
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

STATE_PATH = Path("/Users/wangtangjie/Projects/uniswap-session-pricing/.cache/forum_watch_state.json")
UNISWAP_TOPIC_URL = "https://gov.uniswap.org/t/26297.json"
MORPHO_TOPIC_URL = "https://forum.morpho.org/t/2301.json"
MORPHO_POSTS_URL = "https://forum.morpho.org/t/2301/posts.json"
DEFAULT_PR_REPO = "matsblocknode1957-oss/morpho-liquidation-records"
DEFAULT_PR_NUMBER = 8


def fetch_json(url: str) -> dict | list:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": "rwa-forum-pr-watcher/1.0",
            "Accept": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def strip_html(raw: str) -> str:
    txt = re.sub(r"<[^>]+>", " ", raw or "")
    txt = html.unescape(txt)
    return re.sub(r"\s+", " ", txt).strip()


def extract_likes(post: dict) -> int:
    for act in post.get("actions_summary") or []:
        if act.get("id") == 2:
            return int(act.get("count") or 0)
    return 0


def check_uniswap() -> dict:
    d = fetch_json(UNISWAP_TOPIC_URL)
    posts = d.get("post_stream", {}).get("posts", [])
    by_num = {p.get("post_number"): p for p in posts}
    p10 = by_num.get(10, {})
    p11 = by_num.get(11, {})
    tail = [
        {
            "post_number": p.get("post_number"),
            "username": p.get("username"),
            "created_at": p.get("created_at"),
            "hidden": bool(p.get("hidden")),
            "likes": extract_likes(p),
            "excerpt": strip_html(p.get("cooked", ""))[:220],
        }
        for p in posts
        if (p.get("post_number") or 0) >= 10
    ]
    return {
        "posts_count": int(d.get("posts_count") or 0),
        "highest_post_number": int(d.get("highest_post_number") or 0),
        "views": int(d.get("views") or 0),
        "last_posted_at": d.get("last_posted_at"),
        "post10_likes": extract_likes(p10),
        "post11_hidden": bool(p11.get("hidden", True)),
        "post11_likes": extract_likes(p11),
        "tail_posts": tail,
    }


def check_morpho() -> dict:
    d = fetch_json(MORPHO_TOPIC_URL)
    stream = d.get("post_stream", {}).get("stream", [])
    tail_ids = stream[-10:] if stream else []
    posts = []
    if tail_ids:
        qs = "&".join(f"post_ids[]={pid}" for pid in tail_ids)
        td = fetch_json(f"{MORPHO_POSTS_URL}?{qs}")
        posts = td.get("post_stream", {}).get("posts", [])

    by_num = {p.get("post_number"): p for p in posts}
    p62 = by_num.get(62, {})
    tail = [
        {
            "post_number": p.get("post_number"),
            "username": p.get("username"),
            "created_at": p.get("created_at"),
            "reply_to": p.get("reply_to_post_number"),
            "hidden": bool(p.get("hidden")),
            "likes": extract_likes(p),
            "excerpt": strip_html(p.get("cooked", ""))[:220],
        }
        for p in posts
        if (p.get("post_number") or 0) >= 62
    ]
    return {
        "posts_count": int(d.get("posts_count") or 0),
        "highest_post_number": int(d.get("highest_post_number") or 0),
        "views": int(d.get("views") or 0),
        "last_posted_at": d.get("last_posted_at"),
        "post62_likes": extract_likes(p62),
        "tail_posts": tail,
    }


def check_github_pr(repo: str, pr_num: int) -> dict:
    base = f"https://api.github.com/repos/{repo}"
    pr = fetch_json(f"{base}/pulls/{pr_num}")
    issue_comments = fetch_json(f"{base}/issues/{pr_num}/comments")
    reviews = fetch_json(f"{base}/pulls/{pr_num}/reviews")
    review_comments = fetch_json(f"{base}/pulls/{pr_num}/comments")

    latest_events = []
    for c in issue_comments[-5:]:
        latest_events.append({
            "kind": "issue_comment",
            "id": c.get("id"),
            "user": (c.get("user") or {}).get("login"),
            "created_at": c.get("created_at"),
            "body": (c.get("body") or "").strip()[:240],
        })
    for r in reviews[-5:]:
        latest_events.append({
            "kind": "review",
            "id": r.get("id"),
            "user": (r.get("user") or {}).get("login"),
            "state": r.get("state"),
            "submitted_at": r.get("submitted_at"),
            "body": (r.get("body") or "").strip()[:240],
        })
    for rc in review_comments[-5:]:
        latest_events.append({
            "kind": "review_comment",
            "id": rc.get("id"),
            "user": (rc.get("user") or {}).get("login"),
            "created_at": rc.get("created_at"),
            "body": (rc.get("body") or "").strip()[:240],
        })

    return {
        "url": pr.get("html_url"),
        "state": pr.get("state"),
        "merged": bool(pr.get("merged")),
        "comments": len(issue_comments),
        "reviews": len(reviews),
        "review_comments": len(review_comments),
        "latest_events": latest_events,
    }


def notify_macos(title: str, subtitle: str, body: str) -> None:
    safe_title = title.replace('"', '\\"')
    safe_sub = subtitle.replace('"', '\\"')
    safe_body = body.replace('"', '\\"')[:180]
    script = f'display notification "{safe_body}" with title "{safe_title}" subtitle "{safe_sub}"'
    subprocess.run(["/usr/bin/osascript", "-e", script], check=False)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", default=DEFAULT_PR_REPO)
    parser.add_argument("--pr-number", type=int, default=DEFAULT_PR_NUMBER)
    parser.add_argument("--no-notify", action="store_true")
    args = parser.parse_args()

    prev = {}
    is_seed = not STATE_PATH.exists()
    if not is_seed:
        prev = json.loads(STATE_PATH.read_text(encoding="utf-8"))

    errors = []
    uni = prev.get("uniswap", {})
    mor = prev.get("morpho", {})
    pr_info = prev.get("github_pr", {})

    try:
        uni = check_uniswap()
    except Exception as exc:
        errors.append(f"uniswap_error: {exc}")

    try:
        mor = check_morpho()
    except Exception as exc:
        errors.append(f"morpho_error: {exc}")

    try:
        pr_info = check_github_pr(args.repo, args.pr_number)
    except Exception as exc:
        errors.append(f"github_pr_error: {exc}")

    updates: list[str] = []
    if not is_seed:
        pu = prev.get("uniswap", {})
        if uni.get("highest_post_number", 0) > pu.get("highest_post_number", 0) or uni.get("posts_count", 0) > pu.get("posts_count", 0):
            new_posts = [p for p in uni.get("tail_posts", []) if (p.get("post_number") or 0) > pu.get("highest_post_number", 0)]
            desc = ", ".join(f"#{p['post_number']} @{p['username']}" for p in new_posts) or f"posts_count={uni['posts_count']}"
            updates.append(f"Uniswap #26297 有新回复: {desc}")
        if pu.get("post11_hidden") is True and uni.get("post11_hidden") is False:
            updates.append("Uniswap #26297 #11 楼已解除隐藏并公开！")
        if uni.get("post10_likes", 0) > pu.get("post10_likes", 0) or uni.get("post11_likes", 0) > pu.get("post11_likes", 0):
            updates.append(f"Uniswap #26297 新增点赞 (#10={uni.get('post10_likes')}, #11={uni.get('post11_likes')})")

        pm = prev.get("morpho", {})
        if mor.get("highest_post_number", 0) > pm.get("highest_post_number", 0) or mor.get("posts_count", 0) > pm.get("posts_count", 0):
            new_posts = [p for p in mor.get("tail_posts", []) if (p.get("post_number") or 0) > pm.get("highest_post_number", 0)]
            desc = ", ".join(f"#{p['post_number']} @{p['username']}" for p in new_posts) or f"posts_count={mor['posts_count']}"
            updates.append(f"Morpho #2301 有新楼层: {desc}")
        if mor.get("post62_likes", 0) > pm.get("post62_likes", 0):
            updates.append(f"Morpho #2301 #62 楼新增点赞 (likes={mor.get('post62_likes')})")

        pg = prev.get("github_pr", {})
        if pr_info.get("merged") and not pg.get("merged"):
            updates.append(f"Morpho PR #{args.pr_number} 已被合并 (MERGED)！")
        elif pr_info.get("state") and pg.get("state") and pr_info.get("state") != pg.get("state"):
            updates.append(f"Morpho PR #{args.pr_number} 状态变更: {pg.get('state')} -> {pr_info.get('state')}")
        if (
            pr_info.get("comments", 0) > pg.get("comments", 0)
            or pr_info.get("reviews", 0) > pg.get("reviews", 0)
            or pr_info.get("review_comments", 0) > pg.get("review_comments", 0)
        ):
            updates.append(
                f"Morpho PR #{args.pr_number} 有新评审/评论 "
                f"(comments={pr_info.get('comments')}, reviews={pr_info.get('reviews')}, inline={pr_info.get('review_comments')})"
            )

    new_state = {
        "checked_at_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "uniswap": uni,
        "morpho": mor,
        "github_pr": pr_info,
    }
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    STATE_PATH.write_text(json.dumps(new_state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    has_updates = len(updates) > 0
    if has_updates and not args.no_notify:
        notify_macos("美股代币论坛/PR新动态", f"发现 {len(updates)} 项更新", "；".join(updates))

    out = {
        "seeded_baseline": is_seed,
        "has_updates": has_updates,
        "updates": updates,
        "errors": errors,
        "snapshot": {
            "checked_at_utc": new_state["checked_at_utc"],
            "uniswap_26297": {
                "posts_count": uni.get("posts_count"),
                "highest_post_number": uni.get("highest_post_number"),
                "post11_hidden": uni.get("post11_hidden"),
                "post10_likes": uni.get("post10_likes"),
            },
            "morpho_2301": {
                "posts_count": mor.get("posts_count"),
                "highest_post_number": mor.get("highest_post_number"),
                "post62_likes": mor.get("post62_likes"),
            },
            "morpho_pr": {
                "url": pr_info.get("url"),
                "state": pr_info.get("state"),
                "merged": pr_info.get("merged"),
                "comments": pr_info.get("comments"),
                "reviews": pr_info.get("reviews"),
                "review_comments": pr_info.get("review_comments"),
            },
        },
        "tail_details": {
            "uniswap_tail": uni.get("tail_posts", [])[-3:],
            "morpho_tail": mor.get("tail_posts", [])[-3:],
            "pr_latest_events": pr_info.get("latest_events", []),
        },
    }
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 1 if errors and not (uni or mor or pr_info) else 0


if __name__ == "__main__":
    sys.exit(main())
