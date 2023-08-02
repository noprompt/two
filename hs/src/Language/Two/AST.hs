{-# LANGUAGE GADTs #-}
module Language.Two.AST
    ( Control (..)
    , Object (..)
    , Pattern (..)
    , Var (..))
where

import Data.Sequence (Seq (..))


data Object where
    -- 1, 2, 3, ...
    OInt :: Int -> Object
    -- [ a, b ... ]
    OSeq :: Seq Object -> Object
    -- :x
    OSym :: String -> Int -> Object
    deriving (Eq, Show)


data Var where
    -- ?x
    Logical :: String -> Var
    -- !x
    Mutable :: String -> Var
    -- @x/y
    Special :: String -> String -> Var
    deriving (Eq, Ord, Show)


data Pattern where
    -- p . p
    PCat :: Pattern -> Pattern -> Pattern
    -- 1
    PInt :: Int -> Pattern
    -- %x
    -- PRef :: String -> Pattern
    -- [ p, p ... ]
    PSeq :: Seq Pattern -> Pattern
    -- :x
    PSym :: String -> Pattern
    -- @x/y, ?x, !x
    PVar :: Var -> Pattern
    deriving (Eq, Show)


data Control where
    -- a b ...
    CAll :: Control -> Control -> Control
    -- a | b | ...
    CAny :: Control -> Control -> Control
    -- name { ... }
    CDef :: String -> Control -> Control
    -- exe name
    CExe :: String -> Control
    -- get p
    CGet :: Pattern -> Control
    -- { ... }
    CNew :: Control -> Int -> Control
    -- nop p
    CNop :: Pattern -> Control
    -- a ; b
    COne :: Control -> Control -> Control
    -- set p
    CSet :: Pattern -> Control
    -- req "file.two"
    CReq :: String -> Control
    -- %x p
    -- CRef :: String -> Pattern -> Control a
    deriving (Eq, Show)