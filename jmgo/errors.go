package jmgo

import (
	"errors"
	"fmt"
)

// 公开错误不包含网络目标、响应原文或登录材料。调用方可用 errors.Is 分类处理。
var (
	ErrInvalid     = errors.New("jmgo: 请求参数无效")
	ErrUnavailable = errors.New("jmgo: 来源暂不可用或响应不完整")
	// ErrBrokenImage 表示图片传输截断或已识别的图片数据损坏。仅由消费方决定是否重新读取。
	ErrBrokenImage    = fmt.Errorf("%w: 图片数据损坏或不完整", ErrUnavailable)
	ErrUnsupported    = errors.New("jmgo: 未开放此项能力")
	ErrIdentity       = errors.New("jmgo: 身份已变更或过期")
	ErrCheckin        = errors.New("jmgo: 今日已签到或无法核实状态")
	ErrUnknown        = errors.New("jmgo: 写入结果待核实，请勿自动重试")
	ErrRejected       = errors.New("jmgo: 来源未接受此次操作")
	ErrPartialListing = errors.New("jmgo: 仅部分列表条目可用")
)
