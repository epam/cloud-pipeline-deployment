# Internal Network Load Balancer fronting kube-apiserver (port 6443) on every control-plane
# node -- only created for HA clusters (master_node_count > 1). Single-master clusters keep
# talking to the master node's own private IP directly, unchanged.
resource "aws_lb" "kube_api" {
  count = var.master_node_count > 1 ? 1 : 0

  name               = substr("${local.resource_name_prefix}-kube-api", 0, 32)
  load_balancer_type = "network"
  internal           = true
  subnets            = var.subnet_ids
  security_groups    = [local.cluster_main_security_group_id]

  tags = local.tags
}

resource "aws_lb_target_group" "kube_api" {
  count = var.master_node_count > 1 ? 1 : 0

  name        = substr("${local.resource_name_prefix}-kube-api", 0, 32)
  port        = 6443
  protocol    = "TCP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    protocol            = "TCP"
    port                = "6443"
    healthy_threshold   = 3
    unhealthy_threshold = 3
    interval            = 10
  }

  tags = local.tags
}

resource "aws_lb_listener" "kube_api" {
  count = var.master_node_count > 1 ? 1 : 0

  load_balancer_arn = aws_lb.kube_api[0].arn
  port              = 6443
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.kube_api[0].arn
  }
}

resource "aws_lb_target_group_attachment" "kube_api" {
  for_each = var.master_node_count > 1 ? { for idx, inst in aws_instance.master : idx => inst } : {}

  target_group_arn = aws_lb_target_group.kube_api[0].arn
  target_id        = each.value.private_ip
  port             = 6443
}
