// Pure synthetic OVP v1 VOD source plugin for testing & documentation (MIT License).

export const meta = {
  id: "ovp.example.vod",
  name: "示例点播源 (Synthetic)",
  version: "1.0.0",
  apiVersion: 1,
  kind: "source",
  description: "用于本地自检、搜索、分类、选集和播放测试的虚构数据源",
  author: "OVP Contributors",
};

const CATALOG = [
  {
    id: "syn-101",
    title: "合成电影 · 星际航标",
    type: "movie",
    year: 2026,
    description: "纯虚构演示条目，用于验证详情、选集与评论流程。",
    entryEpisodeId: "ep-101-1",
    playlists: [
      {
        id: "main",
        label: "正片",
        kind: "main",
        episodes: [{ id: "ep-101-1", index: 0, season: 1, episodeNumber: 1, label: "正片 1080P" }],
      },
    ],
  },
  {
    id: "syn-102",
    title: "合成剧集 · 深空档案",
    type: "series",
    year: 2026,
    description: "多集演示剧集，用于验证完播标记与跨源季/集匹配。",
    entryEpisodeId: "ep-102-1",
    playlists: [
      {
        id: "main",
        label: "第一季",
        kind: "main",
        episodes: [
          { id: "ep-102-1", index: 0, season: 1, episodeNumber: 1, label: "第1集" },
          { id: "ep-102-2", index: 1, season: 1, episodeNumber: 2, label: "第2集" },
        ],
      },
    ],
  },
];

export function create(host) {
  return {
    home: {
      async getSections() {
        return {
          items: [
            {
              id: "featured",
              title: "精选推荐",
              layout: "grid",
              items: CATALOG.map(({ playlists, ...rest }) => rest),
            },
          ],
          next: null,
        };
      },
    },
    catalog: {
      async getCategories() {
        return [
          { id: "all", label: "全部" },
          { id: "movie", label: "电影" },
          { id: "series", label: "剧集" },
        ];
      },
      async list({ categoryId }) {
        const filtered = categoryId === "all"
          ? CATALOG
          : CATALOG.filter((item) => item.type === categoryId);
        return {
          items: filtered.map(({ playlists, ...rest }) => rest),
          next: null,
        };
      },
    },
    search: {
      async search({ query }) {
        const q = String(query || "").toLowerCase();
        const matches = CATALOG.filter((m) => m.title.toLowerCase().includes(q));
        return {
          items: matches.map(({ playlists, ...rest }) => rest),
          next: null,
        };
      },
      async suggest({ query }) {
        return CATALOG.filter((m) => m.title.includes(query)).map((m) => m.title);
      },
    },
    media: {
      async getDetail({ id }) {
        const found = CATALOG.find((m) => m.id === id);
        if (!found) {
          throw new host.OvpError("NOT_FOUND", `media '${id}' not found`);
        }
        return found;
      },
      async resolvePlayback({ episodeId }) {
        return {
          streams: [
            {
              url: `https://example.invalid/synthetic/${episodeId}.m3u8`,
              format: "hls",
              label: "1080P HLS",
              height: 1080,
              codec: "h264",
            },
          ],
          servers: [{ id: "default", label: "默认线路" }],
        };
      },
    },
    comments: {
      async list() {
        return {
          items: [
            {
              id: "c-1",
              author: { name: "合成测试用户" },
              text: "这是一条用于验证评论面板渲染的示例评论。",
              likes: 12,
            },
          ],
          next: null,
        };
      },
      async send({ text }) {
        return {
          id: `c-${host.crypto.randomUUID()}`,
          author: { name: "我" },
          text: String(text),
          likes: 0,
        };
      },
    },
    updates: {
      async check({ items }) {
        return items.map((i) => ({
          mediaId: i.mediaId,
          episodeCount: 2,
          latestLabel: "已更新至第2集",
        }));
      },
    },
  };
}
