import { findElementByAnchor } from '../src/anchor-navigation';

function mountPreviewHeadings(ids: string[]): HTMLElement {
    document.body.innerHTML = '<div id="markdown-preview"></div>';
    const preview = document.getElementById('markdown-preview')!;
    for (const id of ids) {
        const heading = document.createElement('h2');
        heading.id = id;
        heading.textContent = id;
        preview.appendChild(heading);
    }
    return preview;
}

describe('Anchor Matching with Five-Level Tolerant Strategy (production findElementByAnchor)', () => {
    it('should match exact anchor IDs', () => {
        mountPreviewHeadings(['section-one', 'section-two', 'facility-类型概览']);

        expect(findElementByAnchor('section-one')?.id).toBe('section-one');
        expect(findElementByAnchor('facility-类型概览')?.id).toBe('facility-类型概览');
    });

    it('should match anchors with multiple consecutive hyphens', () => {
        mountPreviewHeadings([
            'app_metrics-应用性能监控',
            'backend_callback-后端回调追踪',
            'section-two',
        ]);

        expect(findElementByAnchor('app_metrics---应用性能监控')?.id).toBe('app_metrics-应用性能监控');
        expect(findElementByAnchor('backend_callback---后端回调追踪')?.id).toBe('backend_callback-后端回调追踪');
        expect(findElementByAnchor('section---two')?.id).toBe('section-two');
    });

    it('should handle Chinese characters correctly', () => {
        mountPreviewHeadings(['中文标题测试', '高离散度字段说明']);

        expect(findElementByAnchor('中文标题测试')?.id).toBe('中文标题测试');
        expect(findElementByAnchor('高离散度字段说明')?.id).toBe('高离散度字段说明');
    });

    it('should handle mixed Latin and Chinese with hyphens', () => {
        mountPreviewHeadings([
            'app_metrics-应用性能监控',
            'backend-prod-后端生产日志',
            'plog-性能监控',
        ]);

        expect(findElementByAnchor('app_metrics---应用性能监控')?.id).toBe('app_metrics-应用性能监控');
        expect(findElementByAnchor('backend-prod---后端生产日志')?.id).toBe('backend-prod-后端生产日志');
        expect(findElementByAnchor('plog---性能监控')?.id).toBe('plog-性能监控');
    });

    it('should return null for non-existent anchors and empty strings', () => {
        mountPreviewHeadings(['section-one', 'section-two']);

        expect(findElementByAnchor('')).toBeNull();
        expect(findElementByAnchor('non-existent')).toBeNull();
        expect(findElementByAnchor('section-three')).toBeNull();
    });

    it('should prefer exact matches over normalized matches', () => {
        mountPreviewHeadings(['section--two', 'section-two']);

        expect(findElementByAnchor('section--two')?.id).toBe('section--two');
    });

    it('should match underscore and hyphen as equivalent (level 3)', () => {
        mountPreviewHeadings([
            'backend-callback-后端回调追踪',
            'anipop_exporter-日志采集服务',
        ]);

        expect(findElementByAnchor('backend_callback---后端回调追踪')?.id).toBe('backend-callback-后端回调追踪');
        expect(findElementByAnchor('anipop-exporter---日志采集服务')?.id).toBe('anipop_exporter-日志采集服务');
    });

    it('should prioritize exact match over level 2 and level 3 normalization', () => {
        mountPreviewHeadings([
            'backend_callback-后端回调追踪',
            'backend-callback-后端回调追踪',
        ]);

        expect(findElementByAnchor('backend_callback---后端回调追踪')?.id).toBe('backend_callback-后端回调追踪');
    });

    it('should prioritize level 2 (hyphen compression) over level 3 (underscore unification)', () => {
        mountPreviewHeadings([
            'section---two',
            'section_two',
        ]);

        expect(findElementByAnchor('section--two')?.id).toBe('section---two');
    });

    it('should handle real-world TOC link cases from graylog_business_fields.md', () => {
        mountPreviewHeadings([
            'facility-类型概览',
            'app_metrics-应用性能监控',
            'backend_callback-后端回调追踪',
            'backend_prod-后端生产日志',
            'anipop_exporter-日志采集服务',
            'animal_locks_k8s-锁任务调度',
            'plog-性能监控',
            'web_console-web-控制台',
            '高离散度字段说明',
        ]);

        expect(findElementByAnchor('facility-类型概览')?.id).toBe('facility-类型概览');
        expect(findElementByAnchor('app_metrics---应用性能监控')?.id).toBe('app_metrics-应用性能监控');
        expect(findElementByAnchor('backend_callback---后端回调追踪')?.id).toBe('backend_callback-后端回调追踪');
        expect(findElementByAnchor('backend_prod---后端生产日志')?.id).toBe('backend_prod-后端生产日志');
        expect(findElementByAnchor('anipop_exporter---日志采集服务')?.id).toBe('anipop_exporter-日志采集服务');
        expect(findElementByAnchor('animal_locks_k8s---锁任务调度')?.id).toBe('animal_locks_k8s-锁任务调度');
        expect(findElementByAnchor('plog---性能监控')?.id).toBe('plog-性能监控');
        expect(findElementByAnchor('web_console---web-控制台')?.id).toBe('web_console-web-控制台');
        expect(findElementByAnchor('高离散度字段说明')?.id).toBe('高离散度字段说明');
    });

    it('should match AI-generated anchors that omit hyphens at CJK/ASCII boundaries (level 4)', () => {
        mountPreviewHeadings([
            '故障-6-镜像拉取卡死-containerd-ingest-残留',
            '故障-7-kubectl-apply-报-pdb-v1beta1-不存在',
            '故障-21-kubectl-apply-报-ingress-hpa-v1beta1-不存在-k8s-1-26-api-变更',
            '故障-37-webservice-pod-重启后镜像拉取慢',
        ]);

        expect(findElementByAnchor('故障-6镜像拉取卡死containerd-ingest-残留')?.id)
            .toBe('故障-6-镜像拉取卡死-containerd-ingest-残留');
        expect(findElementByAnchor('故障-7kubectl-apply-报-pdb-v1beta1-不存在')?.id)
            .toBe('故障-7-kubectl-apply-报-pdb-v1beta1-不存在');
        expect(findElementByAnchor('故障-37webservice-pod-重启后镜像拉取慢')?.id)
            .toBe('故障-37-webservice-pod-重启后镜像拉取慢');
    });

    it('should match AI-generated anchors with complex special char differences (level 4)', () => {
        mountPreviewHeadings(['故障-21-kubectl-apply-报-ingress-hpa-v1beta1-不存在-k8s-1-26-api-变更']);

        expect(findElementByAnchor('故障-21kubectl-apply-报-ingresshpa-v1beta1-不存在k8s-126-api-变更')?.id)
            .toBe('故障-21-kubectl-apply-报-ingress-hpa-v1beta1-不存在-k8s-1-26-api-变更');
    });

    it('should match AI-generated anchors with underscores replacing hyphens (level 5)', () => {
        mountPreviewHeadings(['故障-6-镜像拉取卡死-containerd-ingest-残留']);

        expect(findElementByAnchor('故障_6镜像拉取卡死containerd_ingest_残留')?.id)
            .toBe('故障-6-镜像拉取卡死-containerd-ingest-残留');
    });

    it('should not match completely different anchors even with level 4/5', () => {
        mountPreviewHeadings(['故障-6-镜像拉取卡死', '数据库连接失败']);

        expect(findElementByAnchor('网络超时')).toBeNull();
        expect(findElementByAnchor('completely-different-section')).toBeNull();
    });

    it('should prefer more specific matches (level 1 > 2 > 3 > 4 > 5) and ignore outer chrome IDs', () => {
        document.body.innerHTML = `
            <div id="search-container"></div>
            <div id="markdown-preview">
                <h2 id="故障-6-镜像">Heading</h2>
                <h2 id="故障6镜像">Compact</h2>
                <h2 id="search-container">Doc Search Heading</h2>
            </div>
        `;

        expect(findElementByAnchor('故障-6-镜像')?.id).toBe('故障-6-镜像');
        expect(findElementByAnchor('故障6镜像')?.id).toBe('故障6镜像');
        const resolved = findElementByAnchor('search-container');
        expect(resolved?.tagName).toBe('H2');
        expect(resolved?.textContent).toBe('Doc Search Heading');
    });
});
