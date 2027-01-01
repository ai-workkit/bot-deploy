{
  "description": "온톨로지 색인기. 문서를 찾거나 읽지 못함",
  "cluster_permissions": ["indices:data/write/bulk"],
  "index_permissions": [
    {
      "index_patterns": ["ontology-search*"],
      "allowed_actions": [
        "indices:admin/aliases/get",
        "indices:admin/create",
        "indices:admin/aliases",
        "indices:admin/delete",
        "indices:admin/refresh*",
        "indices:data/write/bulk*",
        "indices:data/write/index"
      ]
    }
  ]
}
