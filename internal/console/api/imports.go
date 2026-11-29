package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"

	"github.com/xiaoguan521/edgetraffic-os/internal/console/deploy"
	"github.com/xiaoguan521/edgetraffic-os/internal/console/importer"
	"github.com/xiaoguan521/edgetraffic-os/internal/console/store"
	"github.com/xiaoguan521/edgetraffic-os/internal/render"
	"github.com/xiaoguan521/edgetraffic-os/internal/render/conf"
)

// 配置导入（规格书 12.4）：上传 → 生成报告（落库，可下载）→ 确认后应用为草稿。
// 证书与私钥只在内存中保留 30 分钟等待确认，不写入报告、日志或响应；应用时进入证书库（加密存储）。

const (
	importCertTTL    = 30 * time.Minute
	importArchiveTTL = 2 * time.Hour
)

type pendingCerts struct {
	certs   map[string]importer.CertMaterial
	expires time.Time
}

type pendingArchive struct {
	data      []byte
	sealed    string
	encrypted bool
	expires   time.Time
}

var (
	importCerts    sync.Map // import id -> *pendingCerts
	importArchives sync.Map // import id -> *pendingArchive
)

func takeCerts(id uint) map[string]importer.CertMaterial {
	v, ok := importCerts.LoadAndDelete(id)
	if !ok {
		return nil
	}
	p := v.(*pendingCerts)
	if time.Now().After(p.expires) {
		return nil
	}
	return p.certs
}

func sweepCerts() {
	now := time.Now()
	importCerts.Range(func(k, v any) bool {
		if now.After(v.(*pendingCerts).expires) {
			importCerts.Delete(k)
		}
		return true
	})
	importArchives.Range(func(k, v any) bool {
		if now.After(v.(*pendingArchive).expires) {
			importArchives.Delete(k)
		}
		return true
	})
}

func (s *Server) storeImportArchive(id uint, raw []byte) {
	if len(raw) == 0 || len(raw) > maxImportUpload {
		return
	}
	entry := &pendingArchive{expires: time.Now().Add(importArchiveTTL)}
	if s.Deploy != nil && s.Deploy.Box != nil {
		if enc, err := s.Deploy.Box.Seal(string(raw)); err == nil {
			entry.sealed = enc
			entry.encrypted = true
			importArchives.Store(id, entry)
			return
		}
	}
	cp := make([]byte, len(raw))
	copy(cp, raw)
	entry.data = cp
	importArchives.Store(id, entry)
}

func (s *Server) hasImportArchive(id uint) bool {
	v, ok := importArchives.Load(id)
	if !ok {
		return false
	}
	if time.Now().After(v.(*pendingArchive).expires) {
		importArchives.Delete(id)
		return false
	}
	return true
}

func (s *Server) loadImportArchive(id uint) ([]byte, bool) {
	v, ok := importArchives.Load(id)
	if !ok {
		return nil, false
	}
	p := v.(*pendingArchive)
	if time.Now().After(p.expires) {
		importArchives.Delete(id)
		return nil, false
	}
	if p.encrypted {
		if s.Deploy == nil || s.Deploy.Box == nil {
			return nil, false
		}
		raw, err := s.Deploy.Box.Open(p.sealed)
		if err != nil {
			return nil, false
		}
		return []byte(raw), true
	}
	cp := make([]byte, len(p.data))
	copy(cp, p.data)
	return cp, true
}

const maxImportUpload = 20 << 20

// createImport：file 可重复，支持完整输出、压缩包或多份配置文件。
func (s *Server) createImport(c *gin.Context) {
	sweepCerts()
	gid := queryGroup(c)
	if gid == 0 {
		_, _ = fmt.Sscan(c.PostForm("group_id"), &gid)
	}
	g, err := store.First[store.NodeGroup](s.Store, gid)
	if err != nil {
		failErr(c, err)
		return
	}
	form, err := c.MultipartForm()
	if err != nil || len(form.File["file"]) == 0 {
		fail(c, http.StatusBadRequest, "NO_FILE", "请选择要导入的文件")
		return
	}
	headers := form.File["file"]
	if len(headers) > 2000 {
		fail(c, http.StatusBadRequest, "TOO_MANY_FILES", "文件数量超过 2000")
		return
	}
	var files []conf.File
	var total int64
	for _, fh := range headers {
		total += fh.Size
		if total > maxImportUpload {
			fail(c, http.StatusRequestEntityTooLarge, "TOO_LARGE", "文件总大小超过 20 MiB")
			return
		}
		f, err := fh.Open()
		if err != nil {
			failErr(c, err)
			return
		}
		data, err := io.ReadAll(io.LimitReader(f, maxImportUpload+1))
		_ = f.Close()
		if err != nil {
			failErr(c, err)
			return
		}
		files = append(files, conf.File{Name: fh.Filename, Body: data})
	}
	var allowed []netip.Prefix
	for _, p := range strings.Split(g.AllowedCIDRs, ",") {
		if pp, err := netip.ParsePrefix(strings.TrimSpace(p)); err == nil {
			allowed = append(allowed, pp)
		}
	}
	opts := importer.Options{AllowedNet: allowed}
	if s.Deploy != nil {
		if prof, perr := s.Deploy.Profile(gid); perr == nil {
			opts.HTTPPort = prof.HTTP()
			opts.HTTPSPort = prof.HTTPS()
		}
	}
	var rep *importer.Report
	source := "dump"
	data := files[0].Body
	if len(files) > 1 || (strings.HasSuffix(strings.ToLower(files[0].Name), ".conf") && !bytes.Contains(data, []byte("# configuration file "))) {
		source = "files"
		rep, err = importer.FromFiles(files, opts)
	} else if len(data) > 2 && data[0] == 0x1f && data[1] == 0x8b {
		source = "archive"
		rep, err = importer.FromArchive(data, opts)
	} else {
		rep, err = importer.FromDump(data, opts)
	}
	if err != nil {
		fail(c, http.StatusBadRequest, "IMPORT_PARSE_FAILED", err.Error())
		return
	}
	rj, _ := json.Marshal(rep)
	sum := sha256.Sum256(rj)
	fileName := headers[0].Filename
	if len(headers) > 1 {
		fileName = fmt.Sprintf("%s 等 %d 个文件", fileName, len(headers))
	}
	row := &store.ConfigImport{GroupID: gid, Source: source, FileName: fileName, Report: string(rj), ReportSHA256: hex.EncodeToString(sum[:]),
		Sites: rep.Summary.Sites, Full: rep.Summary.Full, Partial: rep.Summary.Partial, Failed: rep.Summary.Failed, Issues: rep.Summary.Issues,
		CreatedBy: c.GetString("user")}
	if err := s.q().ConfigImport.WithContext(c.Request.Context()).Create(row); err != nil {
		failErr(c, err)
		return
	}
	if len(rep.Certificates) > 0 {
		importCerts.Store(row.ID, &pendingCerts{certs: rep.Certificates, expires: time.Now().Add(importCertTTL)})
	}
	if source == "archive" {
		s.storeImportArchive(row.ID, data)
	}
	s.audit(c, "config.import_analyze", "config_import", fmt.Sprint(row.ID), map[string]any{"group": gid, "file": fileName, "source": source,
		"report_sha256": row.ReportSHA256, "summary": rep.Summary})
	c.JSON(http.StatusOK, gin.H{"import": row, "report": rep, "archive_available": s.hasImportArchive(row.ID)})
}

func (s *Server) listImports(c *gin.Context) {
	ci := s.q().ConfigImport
	sel := ci.WithContext(c.Request.Context()).Order(ci.ID.Desc()).Limit(50)
	if g := queryGroup(c); g != 0 {
		sel = sel.Where(ci.GroupID.Eq(g))
	}
	rows, err := sel.Find()
	if err != nil {
		failErr(c, err)
		return
	}
	if rows == nil {
		rows = []*store.ConfigImport{}
	}
	c.JSON(http.StatusOK, rows)
}

func (s *Server) loadImport(c *gin.Context) (*store.ConfigImport, *importer.Report, bool) {
	id, ok := parseID(c)
	if !ok {
		return nil, nil, false
	}
	ci := s.q().ConfigImport
	row, err := ci.WithContext(c.Request.Context()).Where(ci.ID.Eq(id)).First()
	if err != nil {
		failErr(c, store.ErrNotFound)
		return nil, nil, false
	}
	var rep importer.Report
	if err := json.Unmarshal([]byte(row.Report), &rep); err != nil {
		failErr(c, err)
		return nil, nil, false
	}
	return row, &rep, true
}

func (s *Server) getImport(c *gin.Context) {
	row, rep, ok := s.loadImport(c)
	if !ok {
		return
	}
	var result any
	if row.Result != "" {
		_ = json.Unmarshal([]byte(row.Result), &result)
	}
	_, certsPending := importCerts.Load(row.ID)
	c.JSON(http.StatusOK, gin.H{"import": row, "report": rep, "result": result, "certs_pending": certsPending, "archive_available": s.hasImportArchive(row.ID)})
}

// promoteImportToLegacy 直接把导入记录暂存的原始 tar.gz 归档提交为原生兼容配置包审批申请，
// 省去管理员手工在节点运行 export-config 再二次上传的步骤；所有兼容包安全边界（仅管理员、Lua 授权、双人审批、root-master 显式声明）不变。
func (s *Server) promoteImportToLegacy(c *gin.Context) {
	row, _, ok := s.loadImport(c)
	if !ok {
		return
	}
	archive, exists := s.loadImportArchive(row.ID)
	if !exists {
		fail(c, http.StatusGone, "ARCHIVE_EXPIRED", "该导入记录的原始 tar.gz 配置归档已过期或不可用，请在节点执行 push-config 或重新上传 tar.gz 配置包")
		return
	}
	var body struct {
		Note            string `json:"note"`
		SwitchToLegacy  bool   `json:"switch_to_legacy"`
		AllowRootMaster bool   `json:"allow_root_master"`
	}
	if c.Request.ContentLength > 0 {
		if err := c.ShouldBindJSON(&body); err != nil {
			fail(c, http.StatusBadRequest, "BAD_REQUEST", "请求参数无效")
			return
		}
	}
	note := strings.TrimSpace(body.Note)
	if note == "" {
		note = fmt.Sprintf("从配置导入 #%d（%s）一键转为兼容配置包", row.ID, row.FileName)
	}
	if len(note) > 500 {
		fail(c, http.StatusBadRequest, "BAD_REQUEST", "发布说明过长")
		return
	}
	user := c.GetString("user")
	ip := c.ClientIP()
	mode, err := s.Deploy.ManagementMode(row.GroupID)
	if err != nil {
		failErr(c, err)
		return
	}
	if mode != deploy.ManagementModeLegacy {
		if !body.SwitchToLegacy {
			fail(c, http.StatusConflict, "LEGACY_MODE_REQUIRED", "当前节点组不是“兼容配置（legacy）”模式，请先切换模式或在提交时勾选自动切换")
			return
		}
		g, gerr := store.First[store.NodeGroup](s.Store, row.GroupID)
		if gerr != nil {
			failErr(c, gerr)
			return
		}
		if mode != deploy.ManagementModeObserve && g.CurrentRevisionID != "" {
			fail(c, http.StatusConflict, "LEGACY_MODE_REQUIRED", "节点组已在托管模式下发布过配置，请先在“节点”页确认并手动切换为兼容配置模式")
			return
		}
		if err := s.Deploy.SetManagementMode(row.GroupID, deploy.ManagementModeLegacy, user, ip); err != nil {
			failErr(c, err)
			return
		}
	}
	req, err := s.Deploy.RequestLegacy(row.GroupID, note, archive, nil, deploy.LegacyOptions{AllowRootMaster: body.AllowRootMaster}, user, ip)
	if err != nil {
		failErr(c, err)
		return
	}
	s.audit(c, "config.import_to_legacy", "config_import", fmt.Sprint(row.ID), map[string]any{
		"group": row.GroupID, "request_id": req.ID, "switched_mode": mode != deploy.ManagementModeLegacy,
	})
	c.JSON(http.StatusOK, req)
}

// downloadImport 下载报告（JSON），留存审计。
func (s *Server) downloadImport(c *gin.Context) {
	row, _, ok := s.loadImport(c)
	if !ok {
		return
	}
	c.Header("Content-Disposition", fmt.Sprintf(`attachment; filename="import-report-%d.json"`, row.ID))
	c.Data(http.StatusOK, "application/json", []byte(row.Report))
}

// ApplyResult 是应用导入的结果。
type ApplyResult struct {
	Upstreams []string       `json:"upstreams"`
	Certs     []string       `json:"certificates"`
	Sites     []ImportedSite `json:"sites"`
	Snippets  []uint         `json:"snippets"` // 已提交、待另一人审批的片段
	Errors    []string       `json:"errors"`
	// State 是应用进度：applying 表示尚未记录完成（正在应用，或中途出错 / 进程中断，已建的草稿都在上面）；
	// done 表示全部处理完。旧版本写入的结果没有该字段，按已完成处理。
	State string `json:"state,omitempty"`
}

const (
	importApplying = "applying"
	importDone     = "done"
)

type ImportedSite struct {
	ID         uint   `json:"id,omitempty"`
	SourceName string `json:"source_name,omitempty"`
	Name       string `json:"name"`
	Enabled    bool   `json:"enabled"`
	Note       string `json:"note,omitempty"`
}

// applyImport 把报告中的结果写成草稿：上游、证书、站点（有需人工处理的问题时停用）、片段（待审批）。
// 只生成草稿，之后照常预览 → 审批 → 发布。
func (s *Server) applyImport(c *gin.Context) {
	id, ok := parseID(c)
	if !ok {
		return
	}
	res, statusCode, code, msg := s.applyImportByID(c.Request.Context(), id, c.GetString("user"), c.ClientIP())
	if statusCode != 0 {
		fail(c, statusCode, code, msg)
		return
	}
	c.JSON(http.StatusOK, res)
}

func (s *Server) applyImportByID(ctx context.Context, importID uint, user, ip string) (*ApplyResult, int, string, string) {
	ci := s.q().ConfigImport
	row, err := ci.WithContext(ctx).Where(ci.ID.Eq(importID)).First()
	if err != nil {
		return nil, http.StatusNotFound, "NOT_FOUND", store.ErrNotFound.Error()
	}
	var rep importer.Report
	if err := json.Unmarshal([]byte(row.Report), &rep); err != nil {
		return nil, http.StatusInternalServerError, "INTERNAL", err.Error()
	}
	now := time.Now()
	res0, err := ci.WithContext(ctx).Where(ci.ID.Eq(row.ID), ci.AppliedAt.IsNull()).UpdateSimple(ci.AppliedBy.Value(user), ci.AppliedAt.Value(now))
	if err != nil {
		return nil, http.StatusInternalServerError, "INTERNAL", err.Error()
	}
	if res0.RowsAffected != 1 {
		return nil, http.StatusConflict, "ALREADY_APPLIED", "该导入已应用过"
	}
	certMat := takeCerts(row.ID)
	q := s.q()
	res := ApplyResult{Upstreams: []string{}, Certs: []string{}, Sites: []ImportedSite{}, Snippets: []uint{}, Errors: []string{}}

	// 每建好一项就把当前结果写回：中途出错或进程中断时，已建的草稿仍可复核；写入失败不能当成功返回。
	save := func(state string) error {
		res.State = state
		rj, err := json.Marshal(res)
		if err != nil {
			return err
		}
		_, err = ci.WithContext(ctx).Where(ci.ID.Eq(row.ID)).Update(ci.Result, string(rj))
		return err
	}
	// 一条草稿都还没建就记录不了进度：释放领取（证书放回内存，仍受 30 分钟限制），可以直接重试。
	if err := save(importApplying); err != nil {
		if len(certMat) > 0 {
			importCerts.Store(row.ID, &pendingCerts{certs: certMat, expires: time.Now().Add(importCertTTL)})
		}
		if _, e := ci.WithContext(ctx).Where(ci.ID.Eq(row.ID)).UpdateSimple(ci.AppliedBy.Value(""), ci.AppliedAt.Null()); e != nil && s.Log != nil {
			s.Log.Error("import apply: could not release the claim", "import", row.ID, "err", e)
		}
		if s.Log != nil {
			s.Log.Error("import apply: could not record progress", "import", row.ID, "err", err)
		}
		return nil, http.StatusInternalServerError, "RESULT_NOT_SAVED", "无法记录应用进度，尚未创建任何草稿，请稍后重试"
	}
	var saveErr error
	var unrecorded []string // 已创建但最后一次成功记录之后才建的草稿，写进错误提示，方便手工检查
	checkpoint := func() bool {
		if saveErr != nil {
			return false
		}
		// 偶发的一次写入失败重试一次；仍失败就停止创建，避免继续建出记不进结果的草稿
		if saveErr = save(importApplying); saveErr != nil {
			saveErr = save(importApplying)
		}
		return saveErr == nil
	}
	writeAudit := func(action, objType, objID string, detail any) {
		if s.Audit != nil {
			_ = s.Audit.Write(auditE{Username: user, IP: ip, Action: action, ObjectType: objType, ObjectID: objID, Detail: detail})
		}
	}

	// 上游：同名且内容相同则沿用，不同则改名
	upName := map[string]string{}
	for _, u := range rep.Upstreams {
		name := u.Spec.Name
		for i := 2; ; i++ {
			ex, err := q.Upstream.WithContext(ctx).Where(q.Upstream.GroupID.Eq(row.GroupID), q.Upstream.Name.Eq(name)).First()
			if err != nil {
				break
			}
			want, _ := json.Marshal(render.UpstreamGroup{Name: name, Algorithm: u.Spec.Algorithm, Keepalive: u.Spec.Keepalive, Servers: u.Spec.Servers})
			if ex.Spec == string(want) {
				break
			}
			name = fmt.Sprintf("%s-%d", u.Spec.Name, i)
		}
		upName[u.Spec.Name] = name
		spec := u.Spec
		spec.Name = name
		sj, _ := json.Marshal(spec)
		if _, err := q.Upstream.WithContext(ctx).Where(q.Upstream.GroupID.Eq(row.GroupID), q.Upstream.Name.Eq(name)).First(); err == nil {
			continue // 已存在且相同
		}
		if err := s.validateWith(row.GroupID, nil, &spec, "", ""); err != nil {
			res.Errors = append(res.Errors, fmt.Sprintf("上游 %s：%v", name, err))
			continue
		}
		if err := q.Upstream.WithContext(ctx).Create(&store.Upstream{GroupID: row.GroupID, Name: name, Spec: string(sj), UpdatedBy: user}); err != nil {
			res.Errors = append(res.Errors, fmt.Sprintf("上游 %s：%v", name, err))
			continue
		}
		res.Upstreams = append(res.Upstreams, name)
		if !checkpoint() {
			break
		}
	}

	snap := s.Lic.Snapshot()
	for _, sr := range rep.Sites {
		if saveErr != nil {
			break
		}
		if sr.Status == importer.StatusFailed {
			continue
		}
		name := sr.Name
		for i := 2; ; i++ {
			if _, err := q.Site.WithContext(ctx).Where(q.Site.GroupID.Eq(row.GroupID), q.Site.Name.Eq(name)).First(); err != nil {
				break
			}
			name = fmt.Sprintf("%s-%d", sr.Name, i)
		}
		if snap.Payload != nil && snap.Payload.Limits.Sites > 0 {
			if n, _ := q.Site.WithContext(ctx).Count(); n >= int64(snap.Payload.Limits.Sites) {
				res.Errors = append(res.Errors, fmt.Sprintf("站点 %s：已达到授权站点数上限（%d），未导入", sr.Name, snap.Payload.Limits.Sites))
				continue
			}
		}
		spec := sr.Spec
		spec.Routes = append([]render.Route(nil), sr.Spec.Routes...)
		spec.Name = name
		for i := range spec.Routes {
			if spec.Routes[i].Proxy != nil {
				if n, ok := upName[spec.Routes[i].Proxy.Upstream]; ok {
					proxy := *spec.Routes[i].Proxy
					proxy.Upstream = n
					spec.Routes[i].Proxy = &proxy
				}
			}
		}
		enabled := !sr.Blocking()
		note := ""
		if spec.HTTPS != nil {
			spec.HTTPS = &render.TLS{}
			if m, ok := certMat[sr.CertName]; ok && sr.CertFound {
				cert, err := s.Certs.CreateFrom("import", uniqueCertName(s, name), m.CertPEM, m.KeyPEM, user)
				if err != nil {
					res.Errors = append(res.Errors, fmt.Sprintf("站点 %s 的证书：%v", name, err))
					enabled, note = false, "证书导入失败，请在证书库上传后关联"
				} else {
					spec.HTTPS.CertID = cert.ID
					res.Certs = append(res.Certs, cert.Name)
				}
			} else {
				enabled = false
				note = "证书需在证书库上传后关联"
				if sr.CertFound {
					note = "证书已过期未确认（30 分钟），请重新上传或在证书库上传后关联"
				}
			}
		}
		if enabled {
			if err := s.validateWith(row.GroupID, &spec, nil, "", ""); err != nil {
				enabled, note = false, "校验未通过："+err.Error()
			}
		} else if note == "" {
			note = "有需人工处理的指令，处理后启用"
		}
		sj, _ := json.Marshal(spec)
		st := &store.Site{GroupID: row.GroupID, Name: name, Spec: string(sj), Enabled: enabled, Version: 1, UpdatedBy: user}
		if err := q.Site.WithContext(ctx).Create(st); err != nil {
			res.Errors = append(res.Errors, fmt.Sprintf("站点 %s：%v", name, err))
			continue
		}
		res.Sites = append(res.Sites, ImportedSite{ID: st.ID, SourceName: sr.Name, Name: name, Enabled: enabled, Note: note})
		if !checkpoint() {
			unrecorded = append(unrecorded, fmt.Sprintf("站点 %s（#%d）", name, st.ID))
		}
		writeAudit("site.create", "site", name, map[string]any{"group_id": row.GroupID, "domains": spec.Domains, "origin": "import", "import": row.ID, "enabled": enabled})

		submit := func(in deploy.SnippetInput) {
			if saveErr != nil {
				return // 进度已经记不下去：不再创建片段
			}
			in.GroupID, in.SiteID, in.Origin, in.Note = row.GroupID, st.ID, "import", fmt.Sprintf("配置导入 #%d", row.ID)
			sn, issues, err := s.Deploy.SubmitSnippet(in, user, ip)
			switch {
			case err != nil:
				res.Errors = append(res.Errors, fmt.Sprintf("站点 %s 的片段：%v", name, err))
			case len(issues) > 0:
				res.Errors = append(res.Errors, fmt.Sprintf("站点 %s 的片段：%s", name, issues[0]))
			default:
				res.Snippets = append(res.Snippets, sn.ID)
				if !checkpoint() {
					unrecorded = append(unrecorded, fmt.Sprintf("片段 #%d", sn.ID))
				}
			}
		}
		if sr.ServerSnippet != "" {
			submit(deploy.SnippetInput{Scope: "server", Content: sr.ServerSnippet})
		}
		for p, txt := range sr.LocationSnippets {
			submit(deploy.SnippetInput{Scope: "location", RoutePath: p, Content: txt})
		}
	}
	if rep.HTTPSnippet != "" && saveErr == nil {
		sn, issues, err := s.Deploy.SubmitSnippet(deploy.SnippetInput{GroupID: row.GroupID, Scope: "http", Name: fmt.Sprintf("import-%d", row.ID),
			Content: rep.HTTPSnippet, Origin: "import", Note: fmt.Sprintf("配置导入 #%d", row.ID)}, user, ip)
		if err == nil && len(issues) == 0 {
			res.Snippets = append(res.Snippets, sn.ID)
			if !checkpoint() {
				unrecorded = append(unrecorded, fmt.Sprintf("片段 #%d", sn.ID))
			}
		} else if err != nil {
			res.Errors = append(res.Errors, "http 片段："+err.Error())
		}
	}
	if saveErr == nil {
		saveErr = save(importDone)
	}
	writeAudit("config.import_apply", "config_import", fmt.Sprint(row.ID), map[string]any{"group": row.GroupID, "report_sha256": row.ReportSHA256,
		"upstreams": res.Upstreams, "certificates": res.Certs, "sites": len(res.Sites), "snippets": res.Snippets, "errors": len(res.Errors), "result_saved": saveErr == nil})
	if saveErr != nil {
		// 草稿已经建好，但进度没能完整记录：不能当成功返回。复核仍显示最后一次记录的内容；重复应用被拒绝，避免重复创建。
		if s.Log != nil {
			s.Log.Error("import apply: result not saved", "import", row.ID, "err", saveErr)
		}
		msg := fmt.Sprintf("已创建 %d 个站点草稿、%d 个上游，但无法记录应用结果；请到站点页检查，复核按最后记录的进度显示", len(res.Sites), len(res.Upstreams))
		if len(unrecorded) > 0 {
			msg += "。未记录进的草稿：" + strings.Join(unrecorded, "、")
		}
		return nil, http.StatusInternalServerError, "RESULT_NOT_SAVED", msg
	}
	return &res, 0, "", ""
}

var bgCtx = context.Background()

func uniqueCertName(s *Server, base string) string {
	name := "imp-" + base
	for i := 2; ; i++ {
		cq := s.q().Certificate
		if _, err := cq.WithContext(bgCtx).Where(cq.Name.Eq(name)).First(); err != nil {
			return name
		}
		name = fmt.Sprintf("imp-%s-%d", base, i)
	}
}
