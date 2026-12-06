{
  "title": "file-converter (__ENVIRONMENT__)",
  "uid": "file-converter-__ENVIRONMENT__",
  "schemaVersion": 39,
  "version": 1,
  "editable": true,
  "refresh": "30s",
  "time": {
    "from": "now-3h",
    "to": "now"
  },
  "tags": [
    "file-converter",
    "__ENVIRONMENT__"
  ],
  "timezone": "browser",
  "panels": [
    {
      "type": "row",
      "title": "Service (web front)",
      "id": 1,
      "collapsed": false,
      "gridPos": {
        "h": 1,
        "w": 24,
        "x": 0,
        "y": 0
      },
      "panels": []
    },
    {
      "type": "timeseries",
      "title": "Conversions put in the queue per minute",
      "id": 2,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 0,
        "y": 1
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum(rate(converter_enqueued_total{namespace=\"__APP_NAMESPACE__\"}[5m])) * 60",
          "range": true,
          "instant": false,
          "legendFormat": "queued / min"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "HTTP requests per second",
      "id": 3,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 8,
        "y": 1
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum by (endpoint, status) (rate(converter_requests_total{namespace=\"__APP_NAMESPACE__\"}[5m]))",
          "range": true,
          "instant": false,
          "legendFormat": "{{endpoint}} {{status}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "stat",
      "title": "Dependencies up (RDS, S3, SQS)",
      "id": 4,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 16,
        "y": 1
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "min by (dependency) (converter_dependency_up{namespace=\"__APP_NAMESPACE__\"})",
          "range": false,
          "instant": true,
          "legendFormat": "{{dependency}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "bool_yes_no"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "row",
      "title": "Queue and workers",
      "id": 5,
      "collapsed": false,
      "gridPos": {
        "h": 1,
        "w": 24,
        "x": 0,
        "y": 9
      },
      "panels": []
    },
    {
      "type": "timeseries",
      "title": "Messages in SQS",
      "id": 6,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 0,
        "y": 10
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "max by (queue, state) (converter_queue_messages{namespace=\"__APP_NAMESPACE__\"})",
          "range": true,
          "instant": false,
          "legendFormat": "{{queue}} {{state}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "Pods (web, workers)",
      "id": 7,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 8,
        "y": 10
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "count by (container) (kube_pod_container_status_running{namespace=\"__APP_NAMESPACE__\",container=~\"web|worker\"} == 1)",
          "range": true,
          "instant": false,
          "legendFormat": "{{container}}"
        },
        {
          "refId": "B",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "kube_horizontalpodautoscaler_spec_max_replicas{namespace=\"__APP_NAMESPACE__\",horizontalpodautoscaler=\"keda-hpa-file-converter-worker\"}",
          "range": true,
          "instant": false,
          "legendFormat": "workers max"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "Waiting time before conversion (p95)",
      "id": 8,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 16,
        "y": 10
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "histogram_quantile(0.95, sum by (le) (rate(converter_queue_wait_seconds_bucket{namespace=\"__APP_NAMESPACE__\"}[5m])))",
          "range": true,
          "instant": false,
          "legendFormat": "p95"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "s"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "row",
      "title": "Conversions (workers)",
      "id": 9,
      "collapsed": false,
      "gridPos": {
        "h": 1,
        "w": 24,
        "x": 0,
        "y": 18
      },
      "panels": []
    },
    {
      "type": "timeseries",
      "title": "Conversions per minute (by result)",
      "id": 10,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 0,
        "y": 19
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum by (result) (rate(converter_conversions_total{namespace=\"__APP_NAMESPACE__\"}[5m])) * 60",
          "range": true,
          "instant": false,
          "legendFormat": "{{result}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "Conversion time p95 (by type)",
      "id": 11,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 8,
        "y": 19
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "histogram_quantile(0.95, sum by (le, source, target) (rate(converter_conversion_seconds_bucket{namespace=\"__APP_NAMESPACE__\"}[5m])))",
          "range": true,
          "instant": false,
          "legendFormat": "{{source}} → {{target}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "s"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "Conversions running now",
      "id": 12,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 8,
        "x": 16,
        "y": 19
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum(converter_conversions_in_progress{namespace=\"__APP_NAMESPACE__\"})",
          "range": true,
          "instant": false,
          "legendFormat": "running"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "row",
      "title": "Resources",
      "id": 13,
      "collapsed": false,
      "gridPos": {
        "h": 1,
        "w": 24,
        "x": 0,
        "y": 27
      },
      "panels": []
    },
    {
      "type": "timeseries",
      "title": "CPU by pod (cores)",
      "id": 14,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 12,
        "x": 0,
        "y": 28
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum by (pod) (rate(container_cpu_usage_seconds_total{namespace=\"__APP_NAMESPACE__\",container=~\"web|worker\"}[5m]))",
          "range": true,
          "instant": false,
          "legendFormat": "{{pod}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "timeseries",
      "title": "Memory by pod",
      "id": 15,
      "datasource": {
        "type": "prometheus",
        "uid": "thanos"
      },
      "gridPos": {
        "h": 8,
        "w": 12,
        "x": 12,
        "y": 28
      },
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "prometheus",
            "uid": "thanos"
          },
          "expr": "sum by (pod) (container_memory_working_set_bytes{namespace=\"__APP_NAMESPACE__\",container=~\"web|worker\"})",
          "range": true,
          "instant": false,
          "legendFormat": "{{pod}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "bytes"
        },
        "overrides": []
      },
      "options": {}
    },
    {
      "type": "row",
      "title": "AWS (CloudWatch)",
      "id": 16,
      "collapsed": false,
      "gridPos": {
        "h": 1,
        "w": 24,
        "x": 0,
        "y": 36
      },
      "panels": []
    },
    {
      "type": "timeseries",
      "title": "RDS CPU",
      "id": 17,
      "datasource": {
        "type": "cloudwatch",
        "uid": "cloudwatch"
      },
      "gridPos": {
        "h": 8,
        "w": 6,
        "x": 0,
        "y": 37
      },
      "fieldConfig": {
        "defaults": {
          "unit": "percent"
        },
        "overrides": []
      },
      "options": {},
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "cloudwatch",
            "uid": "cloudwatch"
          },
          "region": "__AWS_REGION__",
          "namespace": "AWS/RDS",
          "metricName": "CPUUtilization",
          "dimensions": {
            "DBInstanceIdentifier": "__DB_IDENTIFIER__"
          },
          "statistic": "Average",
          "matchExact": true,
          "queryMode": "Metrics",
          "metricQueryType": 0,
          "metricEditorMode": 0,
          "id": "",
          "period": "60"
        }
      ]
    },
    {
      "type": "timeseries",
      "title": "RDS connections",
      "id": 18,
      "datasource": {
        "type": "cloudwatch",
        "uid": "cloudwatch"
      },
      "gridPos": {
        "h": 8,
        "w": 6,
        "x": 6,
        "y": 37
      },
      "fieldConfig": {
        "defaults": {
          "unit": "short"
        },
        "overrides": []
      },
      "options": {},
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "cloudwatch",
            "uid": "cloudwatch"
          },
          "region": "__AWS_REGION__",
          "namespace": "AWS/RDS",
          "metricName": "DatabaseConnections",
          "dimensions": {
            "DBInstanceIdentifier": "__DB_IDENTIFIER__"
          },
          "statistic": "Average",
          "matchExact": true,
          "queryMode": "Metrics",
          "metricQueryType": 0,
          "metricEditorMode": 0,
          "id": "",
          "period": "60"
        }
      ]
    },
    {
      "type": "timeseries",
      "title": "RDS free storage",
      "id": 19,
      "datasource": {
        "type": "cloudwatch",
        "uid": "cloudwatch"
      },
      "gridPos": {
        "h": 8,
        "w": 6,
        "x": 12,
        "y": 37
      },
      "fieldConfig": {
        "defaults": {
          "unit": "bytes"
        },
        "overrides": []
      },
      "options": {},
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "cloudwatch",
            "uid": "cloudwatch"
          },
          "region": "__AWS_REGION__",
          "namespace": "AWS/RDS",
          "metricName": "FreeStorageSpace",
          "dimensions": {
            "DBInstanceIdentifier": "__DB_IDENTIFIER__"
          },
          "statistic": "Average",
          "matchExact": true,
          "queryMode": "Metrics",
          "metricQueryType": 0,
          "metricEditorMode": 0,
          "id": "",
          "period": "60"
        }
      ]
    },
    {
      "type": "timeseries",
      "title": "SQS oldest message age",
      "id": 20,
      "datasource": {
        "type": "cloudwatch",
        "uid": "cloudwatch"
      },
      "gridPos": {
        "h": 8,
        "w": 6,
        "x": 18,
        "y": 37
      },
      "fieldConfig": {
        "defaults": {
          "unit": "s"
        },
        "overrides": []
      },
      "options": {},
      "targets": [
        {
          "refId": "A",
          "datasource": {
            "type": "cloudwatch",
            "uid": "cloudwatch"
          },
          "region": "__AWS_REGION__",
          "namespace": "AWS/SQS",
          "metricName": "ApproximateAgeOfOldestMessage",
          "dimensions": {
            "QueueName": "__QUEUE_NAME__"
          },
          "statistic": "Maximum",
          "matchExact": true,
          "queryMode": "Metrics",
          "metricQueryType": 0,
          "metricEditorMode": 0,
          "id": "",
          "period": "60"
        }
      ]
    }
  ],
  "templating": {
    "list": []
  },
  "annotations": {
    "list": []
  }
}