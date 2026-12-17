{{- define "lunacast.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "lunacast.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "lunacast.labels" -}}
app.kubernetes.io/name: {{ include "lunacast.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "lunacast.selectorLabels" -}}
app.kubernetes.io/name: {{ include "lunacast.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "lunacast.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "lunacast.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "lunacast.podSpec" -}}
{{- if and (eq .Values.server.cluster.kind "standalone") (or .Values.server.cluster.meshBindIp (gt (int .Values.replicaCount) 1)) -}}
{{- fail "Standalone meetings require one SFU instance with no mesh listener" -}}
{{- end -}}
{{- if or (eq .Values.server.cluster.meshBindIp "0.0.0.0") (eq .Values.server.cluster.meshBindIp "::") -}}
{{- fail "Set an explicit private mesh address" -}}
{{- end -}}
serviceAccountName: {{ include "lunacast.serviceAccountName" . }}
automountServiceAccountToken: false
hostNetwork: true
dnsPolicy: ClusterFirstWithHostNet
terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
nodeSelector:
  kubernetes.io/os: linux
  {{- if eq .Values.workloadKind "DaemonSet" }}
  lunacast.example.com/meeting-node: "true"
  {{- end }}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  seccompProfile:
    type: RuntimeDefault
containers:
  - name: lunacast
    image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
    imagePullPolicy: {{ .Values.image.pullPolicy }}
    command:
      - /usr/local/bin/lunacast
    args:
      - --role=standalone
      - --server-mode={{ .Values.server.serverMode }}
      - --dispatch=$(LUNACAST_DISPATCH)
      - --ebpf-fallback={{ .Values.server.ebpfFallback }}
      - --workers=$(LUNACAST_WORKERS)
      - --quic-engine={{ .Values.server.quicEngine }}
      {{- with .Values.server.quicCC }}
      - --quic-cc={{ . }}
      {{- end }}
      - --node-id-from-hostname
      - --listen=0.0.0.0:{{ .Values.server.quicPort }}
      {{- if .Values.server.cluster.meshBindIp }}
      - --mesh-listen={{ .Values.server.cluster.meshBindIp }}:{{ .Values.server.meshPort }}
      - --mesh-advertise={{ .Values.server.cluster.meshBindIp }}:{{ .Values.server.meshPort }}
      {{- end }}
      - --admin-http=127.0.0.1:{{ .Values.server.adminPort }}
      - --enable-debug-http=false
      - --ws-listen=127.0.0.1:{{ .Values.server.wsPort }}
      - --auto-room-catalog={{ .Values.server.autoRoomCatalog }}
      - --public-uri=$(LUNACAST_PUBLIC_URI)
      - --cluster=$(LUNACAST_CLUSTER_KIND)
      - --cluster-endpoints=$(LUNACAST_CLUSTER_ENDPOINTS)
      - --allowed-origins=$(LUNACAST_ALLOWED_ORIGINS)
      - --require-origin={{ .Values.server.requireOrigin }}
      - --drain-grace-ms=$(LUNACAST_DRAIN_GRACE_MS)
      - --log-format={{ .Values.server.logFormat }}
      - --wt-max-sessions={{ .Values.server.wtMaxSessions }}
      - --cascade-link-cost={{ .Values.server.cluster.cascadeLinkCost }}
      - --cascade-reannounce={{ .Values.server.cluster.cascadeReannounce }}
      - --cascade-reannounce-holddown-ms={{ .Values.server.cluster.cascadeReannounceHolddownMs }}
      - --max-rooms-per-node={{ .Values.server.quotas.maxRoomsPerNode }}
      - --max-client-connections={{ .Values.server.quotas.maxClientConnections }}
      - --max-ingress-bps={{ .Values.server.quotas.maxIngressBps | int }}
      - --max-participants-per-room={{ .Values.server.quotas.maxParticipantsPerRoom }}
      - --max-publish-ops-per-track={{ .Values.server.quotas.maxPublishOpsPerTrack }}
      - --max-catalog-bytes={{ .Values.server.quotas.maxCatalogBytes }}
      - --admin-rate-limit-rpm={{ .Values.server.quotas.adminRateLimitRpm }}
      {{- if .Values.server.agentDispatchWebhook }}
      - --agent-dispatch-webhook={{ .Values.server.agentDispatchWebhook }}
      - --webhook-secret-file=/var/run/lunacast/secrets/webhook-secret
      {{- end }}
      - --cluster-secret-file=/var/run/lunacast/secrets/cluster-secret
      - --cert-seed-file=/var/run/lunacast/secrets/cert-seed
      - --admin-token-file=/var/run/lunacast/secrets/admin-token
      - --auth-jwt-ed25519-pub-file=/var/run/lunacast/secrets/auth-jwt-ed25519-pub
      - --metrics-token-file=/var/run/lunacast/monitoring/metrics-token
      - --revocation-file=/var/lib/lunacast/revocations.log
    envFrom:
      - configMapRef:
          name: {{ include "lunacast.fullname" . }}-config
    env:
      - name: POD_NAME
        valueFrom:
          fieldRef:
            fieldPath: metadata.name
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP
    ports:
      - name: quic-wt
        containerPort: {{ .Values.server.quicPort }}
        hostPort: {{ .Values.server.quicPort }}
        protocol: UDP
      - name: admin-http
        containerPort: {{ .Values.server.adminPort }}
        protocol: TCP
    resources:
      requests:
        cpu: {{ .Values.resources.requests.cpu | quote }}
        memory: {{ .Values.resources.requests.memory | quote }}
      limits:
        memory: {{ .Values.resources.limits.memory | quote }}
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop:
          - ALL
    livenessProbe:
      httpGet:
        host: 127.0.0.1
        path: /livez
        port: {{ .Values.server.adminPort }}
      initialDelaySeconds: 5
      periodSeconds: 10
    readinessProbe:
      httpGet:
        host: 127.0.0.1
        path: /readyz
        port: {{ .Values.server.adminPort }}
      initialDelaySeconds: 3
      periodSeconds: 5
    volumeMounts:
      - name: state
        mountPath: /var/lib/lunacast
      - name: monitoring
        mountPath: /var/run/lunacast/monitoring
        readOnly: true
      - name: secrets
        mountPath: /var/run/lunacast/secrets
        readOnly: true
      - name: tmp
        mountPath: /tmp
volumes:
  - name: state
    persistentVolumeClaim:
      claimName: {{ required "stateClaim is required for durable revocations" .Values.stateClaim }}
  - name: monitoring
    secret:
      secretName: {{ .Values.metricsSecret }}
      defaultMode: 0440
  - name: secrets
    secret:
      secretName: {{ .Values.existingSecret }}
      defaultMode: 0440
  - name: tmp
    emptyDir:
      sizeLimit: 64Mi
{{- end -}}
