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
serviceAccountName: {{ include "lunacast.serviceAccountName" . }}
hostNetwork: true
dnsPolicy: ClusterFirstWithHostNet
terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
nodeSelector:
  kubernetes.io/os: linux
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
      - --mesh-listen=0.0.0.0:{{ .Values.server.meshPort }}
      - --mesh-advertise=$(POD_IP):{{ .Values.server.meshPort }}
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
      - --max-participants-per-room={{ .Values.server.quotas.maxParticipantsPerRoom }}
      - --max-publish-ops-per-track={{ .Values.server.quotas.maxPublishOpsPerTrack }}
      - --max-catalog-bytes={{ .Values.server.quotas.maxCatalogBytes }}
      - --admin-rate-limit-rpm={{ .Values.server.quotas.adminRateLimitRpm }}
      {{- if .Values.server.agentDispatchWebhook }}
      - --agent-dispatch-webhook={{ .Values.server.agentDispatchWebhook }}
      {{- end }}
      - --cluster-secret-file=/var/run/lunacast/secrets/cluster-secret
      - --cert-seed-file=/var/run/lunacast/secrets/cert-seed
      - --admin-token-file=/var/run/lunacast/secrets/admin-token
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
      - name: LUNACAST_AUTH_JWT_SECRET
        valueFrom:
          secretKeyRef:
            name: {{ .Values.existingSecret }}
            key: auth-jwt-secret
            optional: true
      - name: LUNACAST_AUTH_JWT_ED25519_PUB
        valueFrom:
          secretKeyRef:
            name: {{ .Values.existingSecret }}
            key: auth-jwt-ed25519-pub
            optional: true
    ports:
      - name: quic-wt
        containerPort: {{ .Values.server.quicPort }}
        hostPort: {{ .Values.server.quicPort }}
        protocol: UDP
      - name: mesh-quic
        containerPort: {{ .Values.server.meshPort }}
        hostPort: {{ .Values.server.meshPort }}
        protocol: UDP
      - name: ws-qmux
        containerPort: {{ .Values.server.wsPort }}
        hostPort: {{ .Values.server.wsPort }}
        protocol: TCP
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
      - name: secrets
        mountPath: /var/run/lunacast/secrets
        readOnly: true
      - name: tmp
        mountPath: /tmp
volumes:
  - name: secrets
    secret:
      secretName: {{ .Values.existingSecret }}
      defaultMode: 0400
  - name: tmp
    emptyDir:
      sizeLimit: 64Mi
{{- end -}}
